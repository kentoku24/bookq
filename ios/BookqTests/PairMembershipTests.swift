import BookqCore
import XCTest
@testable import Bookq

/// C15–C20: the saved seat belongs to server+account, sign-out/server
/// switch say LEAVE, leaving a broken line is said on another one, and a
/// seat that is gone ends the pair / returns the leader to waiting.
@MainActor
final class PairMembershipTests: XCTestCase {

    private func deployed(_ texts: [String]) -> [[String: Any]] {
        texts.map { text in
            (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
                as? [String: Any] ?? [:]
        }
    }

    private func waitUntil(timeout: TimeInterval = 5,
                           _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private func waitForFrame(_ wire: PairWire, _ type: String,
                              count: Int = 1,
                              timeout: TimeInterval = 5) async -> [String: Any] {
        let ok = await waitUntil(timeout: timeout) {
            self.deployed(wire.sent()).filter {
                $0["type"] as? String == type
            }.count >= count
        }
        XCTAssertTrue(ok, "expected \(count) \(type) frame(s)")
        return deployed(wire.sent()).filter {
            $0["type"] as? String == type
        }.last ?? [:]
    }

    // MARK: - C15

    func testANewStoreResumesTheSavedSeat() async throws {
        for role in [PairRole.leader, .follower] {
            let key = "test.pair.777.\(role.rawValue).\(UUID().uuidString)"
            defer { UserDefaults.standard.removeObject(forKey: key) }
            let clock = ManualPairClock()
            let wire1 = PairWire()
            let store1 = PairStore(
                url: { URL(string: "ws://pair.test/ws/reader-sync") },
                token: { "tok" },
                transportFactory: { wire1.makeTransport() },
                persistKey: { key },
                clock: clock)
            let task = Task { @MainActor in
                if role == .leader {
                    try await store1.create()
                } else {
                    try await store1.join(code: "123456")
                }
            }
            let entryType = role == .leader ? "CREATE" : "JOIN"
            let entry = await waitForFrame(wire1, entryType)
            let bind: [String: Any] = [
                "sessionId": "s1",
                "memberId": role == .leader ? "m1" : "m2",
                "role": role.rawValue,
                "resumeToken": role == .leader ? "rt1" : "rt2",
                "code": "123456",
            ]
            wire1.emit(PairHarness.json([
                "v": 1, "type": "ACK",
                "requestId": entry["requestId"] as? String ?? "",
                "request": entryType, "data": bind,
            ]))
            try await task.value
            let h = PairHarness()
            defer { h.cleanup() }
            let built = h.buildManifest(folder: "Works/Vol1",
                                        pages: ["p1.png", "p2.png"])
            let data = try JSONSerialization.data(withJSONObject: built.obj)
            let text = String(decoding: data, as: UTF8.self)
            wire1.emit(PairHarness.json([
                "v": 1, "type": "MANIFEST", "kind": "manifest-chunk",
                "sessionId": "s1", "workEpoch": 1, "manifestVersion": 1,
                "digest": built.digest, "index": 0, "count": 1,
                "data": text,
            ]))
            _ = await waitForFrame(wire1, "READY")
            wire1.emit(PairHarness.json(h.stateFrame(rev: 10)))
            let projected = await waitUntil {
                store1.projection != nil && store1.status == .paired
            }
            XCTAssertTrue(projected)
            XCTAssertNotNil(UserDefaults.standard.data(forKey: key))
            let original = try XCTUnwrap(store1.member)
            XCTAssertEqual(original.role, role.rawValue)

            // Drop the old store (as the app being killed does) and make a
            // fresh one over the same save.
            let wire2 = PairWire()
            let store2 = PairStore(
                url: { URL(string: "ws://pair.test/ws/reader-sync") },
                token: { "tok" },
                transportFactory: { wire2.makeTransport() },
                persistKey: { key },
                clock: ManualPairClock())
            store2.bootResume()
            let resume = await waitForFrame(wire2, "RESUME")
            let sent = deployed(wire2.sent())
            XCTAssertEqual(sent.first?["type"] as? String, "RESUME",
                           "the first frame of a resumed store is RESUME")
            XCTAssertEqual(resume["sessionId"] as? String, original.sessionId)
            let payload = resume["payload"] as? [String: Any]
            XCTAssertEqual(payload?["memberId"] as? String, original.memberId)
            XCTAssertEqual(payload?["resumeToken"] as? String,
                           original.resumeToken)
            wire2.emit(PairHarness.json([
                "v": 1, "type": "ACK",
                "requestId": resume["requestId"] as? String ?? "",
                "request": "RESUME", "data": bind,
            ]))
            let bound = await waitUntil { store2.status == .paired }
            XCTAssertTrue(bound)
            XCTAssertEqual(store2.role, role, "the same seat keeps its role")
        }
    }

    // MARK: - C16

    func testAnotherAccountNeverResumesThePair() async throws {
        let h = PairHarness(email: "a@x")
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey))

        // Sign-in expires: no LEAVE, the save stays for a@x.
        h.model.auth.logout()
        h.model.sessionDidExpire()
        XCTAssertTrue(h.frames("LEAVE").isEmpty)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey))
        XCTAssertEqual(h.model.phase, .login)

        // b@x signs in: a@x's seat is not resumed.
        h.model.auth.testSeed(
            PairHarness.tokenPair(email: "b@x", origin: h.serverURL),
            origin: h.serverURL)
        h.model.didLogin()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(h.frames("RESUME").isEmpty)
        XCTAssertEqual(h.model.pair.status, .idle)
        XCTAssertFalse(h.model.showsPairedReader)
        XCTAssertFalse(h.model.pair.pairedReaderOpen)

        // a@x signs back in: the saved seat is resumed exactly once.
        h.model.auth.testSeed(
            PairHarness.tokenPair(email: "a@x", origin: h.serverURL),
            origin: h.serverURL)
        h.model.didLogin()
        let ok = await h.waitUntilAsync {
            self.hFrames(h, "RESUME").count == 1
        }
        XCTAssertTrue(ok, "a@x did not resume their saved seat")
        XCTAssertTrue(h.frames("LEAVE").isEmpty)

        // The pre-v2 host-only key is never read and is deleted.
        let defaults = UserDefaults.standard
        let legacy = "bookq.pairSync.v1.\(h.host)"
        defaults.set(Data("x".utf8), forKey: legacy)
        AppModel.removeLegacyPairKeys()
        XCTAssertNil(defaults.object(forKey: legacy))
    }

    private func hFrames(_ h: PairHarness, _ type: String) -> [[String: Any]] {
        h.frames(type)
    }

    // MARK: - C17

    func testSigningOutLeavesThePair() async throws {
        // Sign out.
        do {
            let h = PairHarness(email: "a@x")
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey))
            h.model.logout()
            let leave = await h.waitUntilAsync {
                h.frames("LEAVE").count == 1 && h.wire.closeCount >= 1
            }
            XCTAssertTrue(leave)
            XCTAssertEqual(h.frames("LEAVE").count, 1)
            XCTAssertNil(UserDefaults.standard.data(forKey: h.persistKey))
            // Returning to the same URL and signing in resumes nothing.
            h.model.auth.testSeed(
                PairHarness.tokenPair(email: "a@x", origin: h.serverURL),
                origin: h.serverURL)
            h.model.didLogin()
            try await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertTrue(h.frames("RESUME").isEmpty)
            XCTAssertEqual(h.frames("LEAVE").count, 1)
        }
        // Server URL change.
        do {
            let h = PairHarness(email: "a@x")
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey))
            h.model.config.serverURLString = "http://127.0.0.2"
            h.model.serverURLChanged()
            let leave = await h.waitUntilAsync {
                h.frames("LEAVE").count == 1 && h.wire.closeCount >= 1
            }
            XCTAssertTrue(leave)
            XCTAssertNil(UserDefaults.standard.data(forKey: h.persistKey))
            // Back to the original URL + same account: still no RESUME.
            h.model.config.serverURLString = h.serverURL.absoluteString
            h.model.serverURLChanged()
            h.model.auth.testSeed(
                PairHarness.tokenPair(email: "a@x", origin: h.serverURL),
                origin: h.serverURL)
            h.model.didLogin()
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.frames("RESUME").isEmpty)
            XCTAssertEqual(h.frames("LEAVE").count, 1)
        }
    }

    /// Review regression (#777): a detached connected-leave send may finish
    /// after logout/server-switch, but it owns only its socket. It must not
    /// finish or clear the replacement pair created on the same store.
    func testAReplacedPairSurvivesTheOldConnectedLeave() async throws {
        let h = PairHarness(email: "a@x")
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)

        h.wire.holdNextSends(1)
        h.model.pair.leave()
        guard case .ended(let reason) = h.model.pair.status else {
            XCTFail("connected leave must end local state synchronously")
            return
        }
        XCTAssertEqual(reason, "left")
        let held = await h.waitUntil { h.wire.heldSendCount == 1 }
        XCTAssertTrue(held, "old LEAVE did not reach the held transport send")

        h.model.pair.accountChanged()
        let replacement = Task { @MainActor in
            try await h.model.pair.create()
        }
        let create = await h.waitForSent("CREATE", count: 2)
        h.emitAck(create, request: "CREATE",
                  data: h.bindData(role: .leader, sessionId: "s2"))
        try await replacement.value
        XCTAssertEqual(h.model.pair.member?.sessionId, "s2")
        XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey))

        h.wire.releaseHeldSends()
        _ = await h.waitUntil { h.frames("LEAVE").count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.model.pair.member?.sessionId, "s2",
                       "old leave completion ended the replacement pair")
        XCTAssertEqual(h.model.pair.status, .paired)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey),
                        "old leave completion cleared the replacement save")
    }

    /// Same ownership fence for the slower path: CREATE was on the wire but
    /// unACKed when leave began. The detached watcher may use that ACK to
    /// address LEAVE, yet its completion still must not mutate a new pair.
    func testAReplacedPairSurvivesTheOldEntryLeave() async throws {
        let h = PairHarness(email: "a@x")
        defer { h.cleanup() }
        let firstEntry = Task { @MainActor in
            try await h.model.pair.create()
        }
        let firstCreate = await h.waitForSent("CREATE")

        h.wire.holdNextSends(1)
        h.model.pair.leave()
        h.model.pair.accountChanged()
        do {
            try await firstEntry.value
            XCTFail("the superseded first entry should have been cancelled")
        } catch { /* expected */ }

        // Even after accountChanged invalidated the link generation, the
        // detached watcher can still use the old ACK solely to address LEAVE.
        h.emitAck(firstCreate, request: "CREATE",
                  data: h.bindData(role: .leader, sessionId: "s1"))
        var polls = 0
        while h.wire.heldSendCount == 0 && polls < 20 {
            await h.clock.advance(by: 0.05)
            try await Task.sleep(nanoseconds: 5_000_000)
            polls += 1
        }
        XCTAssertEqual(h.wire.heldSendCount, 1,
                       "old entry LEAVE did not reach the held transport send")

        let replacement = Task { @MainActor in
            try await h.model.pair.create()
        }
        let secondCreate = await h.waitForSent("CREATE", count: 2)
        h.emitAck(secondCreate, request: "CREATE",
                  data: h.bindData(role: .leader, sessionId: "s2"))
        try await replacement.value
        XCTAssertEqual(h.model.pair.member?.sessionId, "s2")

        h.wire.releaseHeldSends()
        _ = await h.waitUntil { h.frames("LEAVE").count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.frames("LEAVE").first?["sessionId"] as? String, "s1",
                       "detached entry LEAVE used the old session id")
        XCTAssertEqual(h.model.pair.member?.sessionId, "s2",
                       "old entry-leave completion ended the replacement pair")
        XCTAssertEqual(h.model.pair.status, .paired)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey),
                        "old entry-leave completion cleared the replacement save")
    }

    // MARK: - C18

    func testThePairCanBeLeftWhileReconnecting() async throws {
        // Offline without a pair: the pairing button is disabled.
        do {
            let h = PairHarness(initialOnline: false)
            defer { h.cleanup() }
            XCTAssertFalse(h.model.online.isOnline)
            XCTAssertFalse(h.model.canOpenPairing)
        }
        // Offline with a pair in hand (and while reconnecting): enabled,
        // and the sheet offers ペアを解除.
        do {
            let h = PairHarness(initialOnline: false)
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            XCTAssertFalse(h.model.online.isOnline)
            XCTAssertTrue(h.model.canOpenPairing)
            XCTAssertTrue(h.model.pairSheetItems.contains("ペアを解除"))
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.isReconnecting }
            XCTAssertTrue(h.model.canOpenPairing)
            XCTAssertTrue(h.model.pairSheetItems.contains("ペアを解除"))
        }
    }

    // MARK: - C19

    func testLeavingWithoutALineIsSaidOnAnother() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }
        h.wire.failNextConnects(1)
        let connectsBeforeLeave = h.wire.connectCount
        h.model.pair.leave()
        guard case .ended(let reason) = h.model.pair.status else {
            XCTFail("local pair must end immediately"); return
        }
        XCTAssertEqual(reason, "left")
        XCTAssertNil(UserDefaults.standard.data(forKey: h.persistKey))

        // First new connection fails; one virtual second later the second
        // one RESUMEs and, after its ACK, LEAVEs once.
        _ = await h.waitUntil { h.wire.connectCount > connectsBeforeLeave }
        try await Task.sleep(nanoseconds: 30_000_000)
        await h.clock.advance(by: 1)
        let resume = await h.waitForSent("RESUME")
        XCTAssertEqual(resume["sessionId"] as? String, "s1")
        let resumePayload = resume["payload"] as? [String: Any]
        XCTAssertEqual(resumePayload?["memberId"] as? String, "m1")
        XCTAssertEqual(resumePayload?["resumeToken"] as? String, "rt1")
        h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.frames("LEAVE").count == 1 }
        XCTAssertEqual(h.frames("LEAVE").count, 1)
        let lastConnection = h.wire.perConnectionSent().last ?? []
        XCTAssertEqual(deployed(lastConnection).map { $0["type"] as? String },
                       ["RESUME", "LEAVE"])
        XCTAssertEqual(h.frames("LEAVE").first?["sessionId"] as? String, "s1")
        guard case .ended(let still) = h.model.pair.status else {
            XCTFail("expected ended"); return
        }
        XCTAssertEqual(still, "left")

        // END is the server's delivery confirmation for the lifecycle-v1
        // leave. Once it arrives the retry loop must stand down.
        let connectionsAfterLeave = h.wire.connectCount
        let closesBeforeEND = h.wire.closeCount
        h.emit(["v": 1, "type": "END", "sessionId": "s1",
                "scope": "member", "memberId": "m1", "reason": "left"])
        let confirmed = await h.waitUntil {
            h.wire.closeCount > closesBeforeEND
        }
        XCTAssertTrue(confirmed, "END did not complete the resignation attempt")
        await h.clock.advance(by: 12)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(h.wire.connectCount, connectionsAfterLeave,
                       "resignation retried after END confirmed the leave")
    }

    /// Review regression (#777): when RESUME succeeds but the LEAVE write
    /// itself fails, that frame was never transmitted. The leave must stay
    /// eligible for another attempt inside the 300-second resume window.
    func testALeaveSendFailureIsRetried() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }
        h.model.pair.leave()

        // First resignation connection: RESUME ACK arrives, then the LEAVE
        // write itself throws. Nothing is recorded on the wire.
        let firstResume = await h.waitForSent("RESUME")
        let connectionsAfterFirst = h.wire.connectCount
        h.wire.failNextSends(1)
        h.emitAck(firstResume, request: "RESUME",
                  data: h.bindData(role: .leader))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.frames("LEAVE").count, 0,
                       "a failed LEAVE send must not be recorded as transmitted")
        XCTAssertEqual(h.wire.connectCount, connectionsAfterFirst,
                       "retry fired before the one-second backoff")

        // The retry loop dials a fresh connection one virtual second later;
        // this LEAVE succeeds and END terminates the resignation loop.
        await h.clock.advance(by: 1)
        let retried = await h.waitUntil {
            h.wire.connectCount > connectionsAfterFirst
        }
        XCTAssertTrue(retried, "failed LEAVE send was not retried")
        let secondResume = await h.waitForSent("RESUME", count: 2)
        h.emitAck(secondResume, request: "RESUME",
                  data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.frames("LEAVE").count == 1 }
        let connectionsAfterRetry = h.wire.connectCount
        let closesBeforeEND = h.wire.closeCount
        h.emit(["v": 1, "type": "END", "sessionId": "s1",
                "scope": "member", "memberId": "m1", "reason": "left"])
        let confirmed = await h.waitUntil {
            h.wire.closeCount > closesBeforeEND
        }
        XCTAssertTrue(confirmed, "END did not complete the retried resignation")
        await h.clock.advance(by: 12)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(h.wire.connectCount, connectionsAfterRetry,
                       "resignation continued after END confirmed the retry")
    }

    // MARK: - C20 (leaving gives up)

    func testLeavingGivesUpAfterFiveMinutes() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        h.wire.failAll(true)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }
        // Leave 100s after the disconnect.
        await h.clock.advance(by: 100)
        let beforeLeave = h.wire.connectCount
        h.model.pair.leave()
        let firstAttempt = await h.waitUntil {
            h.wire.connectCount > beforeLeave
        }
        XCTAssertTrue(firstAttempt, "the resignation line is tried at once")
        try await Task.sleep(nanoseconds: 30_000_000)
        let atLeave = h.wire.connectCount
        // Keep trying until 300s from the disconnect.
        await h.clock.advance(by: 200)
        try await Task.sleep(nanoseconds: 60_000_000)
        let at300 = h.wire.connectCount
        XCTAssertGreaterThan(at300, atLeave,
                             "resignation keeps trying until 300s")
        // No attempt from 300s to 600s.
        await h.clock.advance(by: 300)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(h.wire.connectCount, at300,
                       "resignation stops at the resume window")
    }

    // MARK: - C20 (the other's lost seat)

    func testTheOthersLostSeatEndsThePair() async throws {
        // Follower receives END(resume_expired): ended, no save, no reconnect.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
            XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey))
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
            XCTAssertNil(UserDefaults.standard.data(forKey: h.persistKey))
            XCTAssertNil(h.model.pair.projection)
            XCTAssertFalse(h.model.showsPairedReader)
            await h.clock.advance(by: 300)
            XCTAssertEqual(h.wire.connectCount, connects)
        }
        // Leader gets waitng STATE with no follower + a new code INVITE:
        // stays waiting, keeps the save, closes the paired screen.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            XCTAssertTrue(h.model.showsPairedReader)
            let onlyLeader: [String: Any] = [
                "m1": ["role": "leader", "status": "active",
                       "name": "iPhone", "ready": true],
            ]
            h.emit(h.stateFrame(rev: 11, phase: "waiting", spreadId: nil,
                                presence: onlyLeader))
            h.emit([
                "v": 1, "type": "INVITE", "sessionId": "s1",
                "invite": [
                    "inviteEpoch": 2, "inviteVersion": 2,
                    "state": "open", "expiresInSec": 300,
                    "code": "654321", "guestToken": "gt-new",
                ],
            ])
            _ = await h.waitUntil {
                h.model.pair.status == .waiting &&
                    h.model.pair.code == "654321"
            }
            XCTAssertEqual(h.model.pair.status, .waiting)
            XCTAssertEqual(h.model.pair.code, "654321")
            XCTAssertNotNil(UserDefaults.standard.data(forKey: h.persistKey))
            XCTAssertFalse(h.model.showsPairedReader)
            XCTAssertFalse(h.model.pair.pairedReaderOpen)
        }
    }
}
