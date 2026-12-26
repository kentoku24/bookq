import BookqCore
import XCTest
@testable import Bookq

/// C27–C30: the follower reads alone on their own device, the leader can
/// close the shared reader and come back to the same spread, and a closed
/// reader ignores the same book's one-spread shift.
@MainActor
final class PairRoleTests: XCTestCase {

    // MARK: - C27

    func testTheFollowerReadsAlone() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .follower, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
        h.model.openWork("Other")
        let opened = await h.waitUntil {
            h.model.openReader == .solo(path: "Other", fromStart: false)
        }
        XCTAssertTrue(opened)
        XCTAssertEqual(h.model.openReader,
                       .solo(path: "Other", fromStart: false))
        XCTAssertTrue(h.model.pair.paired, "the pair goes on")
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(h.frames("OPEN_WORK").isEmpty)
    }

    // MARK: - C28, C29

    func testTheLeaderClosesAndComesBack() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        XCTAssertTrue(h.model.showsPairedReader)
        XCTAssertEqual(h.model.pair.projection?.spreadIndex, 0)

        // Closing while reading sends SET_ACTIVITY(selecting) exactly once.
        h.model.closePairedReader()
        _ = await h.waitUntil { h.frames("SET_ACTIVITY").count == 1 }
        XCTAssertEqual(h.frames("SET_ACTIVITY").count, 1)
        XCTAssertEqual(
            (h.frames("SET_ACTIVITY").first?["payload"] as? [String: Any])?["state"]
                as? String, "selecting")
        XCTAssertFalse(h.model.showsPairedReader)
        XCTAssertFalse(h.model.pair.pairedReaderOpen)

        // The selecting STATE reaches the shelf.
        h.emit(h.stateFrame(rev: 11, phase: "selecting", spreadId: nil))
        _ = await h.waitUntil { h.model.pair.phase == .selecting }
        XCTAssertEqual(h.model.pairShelfNote,
                       "ペア中: 次の作品を選ぶか、ここから戻る")

        // Background and back while selecting: suspended, active, selecting.
        h.model.scenePhaseChanged(.background)
        _ = await h.waitUntil {
            h.frames("SET_ACTIVITY").count >= 2
        }
        h.model.scenePhaseChanged(.active)
        _ = await h.waitUntil {
            h.frames("SET_ACTIVITY").count >= 4
        }
        let states = h.frames("SET_ACTIVITY").compactMap {
            ($0["payload"] as? [String: Any])?["state"] as? String
        }
        XCTAssertEqual(Array(states.suffix(3)),
                       ["suspended", "active", "selecting"])

        // Pressing the shelf row sends active once and returns to the same
        // spread when the reading STATE lands.
        let activeBefore = states.filter { $0 == "active" }.count
        h.model.reenterPairedReader()
        _ = await h.waitUntil {
            let now = h.frames("SET_ACTIVITY").compactMap {
                ($0["payload"] as? [String: Any])?["state"] as? String
            }.filter { $0 == "active" }.count
            return now == activeBefore + 1
        }
        XCTAssertEqual(
            h.frames("SET_ACTIVITY").compactMap {
                ($0["payload"] as? [String: Any])?["state"] as? String
            }.filter { $0 == "active" }.count,
            activeBefore + 1)
        h.emit(h.stateFrame(rev: 12, phase: "reading", spreadId: "s0"))
        let back = await h.waitUntil {
            h.model.pair.phase == .reading &&
                h.model.showsPairedReader &&
                h.model.pair.pairedReaderOpen
        }
        XCTAssertTrue(back)
        XCTAssertEqual(h.model.pair.projection?.spreadIndex, 0)

        // Closing again, then hiding the book: no return.
        h.model.closePairedReader()
        _ = await h.waitUntil {
            h.model.pairSuppressedEpoch == h.model.pair.lastState?.workEpoch
        }
        h.emit(h.stateFrame(rev: 13, phase: "selecting", spreadId: nil))
        _ = await h.waitUntil { h.model.pair.phase == .selecting }
        h.model.visibility.testApply(owner: "o", revision: 2,
                                     roots: ["Works"])
        XCTAssertEqual(h.model.pairShelfNote,
                       "ペア中: 作品を選んでください")
        let activeFrames = h.frames("SET_ACTIVITY").filter {
            ($0["payload"] as? [String: Any])?["state"] as? String == "active"
        }.count
        h.model.reenterPairedReader()
        try await Task.sleep(nanoseconds: 80_000_000)
        let activeNow = h.frames("SET_ACTIVITY").filter {
            ($0["payload"] as? [String: Any])?["state"] as? String == "active"
        }.count
        XCTAssertEqual(activeNow, activeFrames, "a hidden book is not returned to")
        XCTAssertFalse(h.model.showsPairedReader)
    }

    /// Review regression (#777): once the server's work commit arrives,
    /// the leader's stale browse flag must not put the pair back into
    /// selecting on foreground return or RESUME. A failed load keeps the
    /// old work generation and therefore keeps the reassertion.
    func testACommittedWorkStopsSelectingReassertion() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)

        h.model.closePairedReader()
        _ = await h.waitUntil { h.frames("SET_ACTIVITY").count == 1 }
        h.emit(h.stateFrame(rev: 11, phase: "selecting", spreadId: nil))
        _ = await h.waitUntil { h.model.pair.phase == .selecting }

        XCTAssertTrue(h.model.pair.openWork(
            folder: "Works/Vol2",
            page: PairPageRef(folder: "Works/Vol2", name: "q1.png")))
        _ = await h.waitForSent("OPEN_WORK")
        let replacement = h.buildManifest(folder: "Works/Vol2",
                                          pages: ["q1.png", "q2.png"])
        h.emitManifest(replacement, epoch: 2, mv: 2)
        _ = await h.waitForSent("READY", count: 2)
        h.emit(h.stateFrame(rev: 12, epoch: 2, mv: 2,
                            phase: "reading", spreadId: "s0"))
        _ = await h.waitUntil {
            h.model.pair.projection?.ref?.name == "q1.png"
        }

        @MainActor func selectingCount() -> Int {
            h.frames("SET_ACTIVITY").filter {
                ($0["payload"] as? [String: Any])?["state"] as? String == "selecting"
            }.count
        }

        // Foreground return while still connected: active only, no stale
        // selecting after the committed second work.
        let beforeForeground = selectingCount()
        h.model.scenePhaseChanged(.background)
        _ = await h.waitUntil {
            h.frames("SET_ACTIVITY").contains {
                ($0["payload"] as? [String: Any])?["state"] as? String == "suspended"
            }
        }
        h.model.scenePhaseChanged(.active)
        _ = await h.waitUntil {
            h.frames("SET_ACTIVITY").contains {
                ($0["payload"] as? [String: Any])?["state"] as? String == "active"
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(selectingCount(), beforeForeground,
                       "foreground re-sent selecting after the work commit")

        // RESUME does not re-open browse either (the server's RESUME path
        // never cleared it; only the suspend flag needs reassertion there).
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }
        await h.clock.advance(by: 1)
        let resume = await h.waitForSent("RESUME")
        let beforeResume = selectingCount()
        h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.model.pair.status == .paired }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(selectingCount(), beforeResume,
                       "RESUME re-sent selecting after the work commit")
    }

    func testAFailedWorkLoadKeepsSelectingReassertion() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)

        h.model.closePairedReader()
        _ = await h.waitUntil { h.frames("SET_ACTIVITY").count == 1 }
        h.emit(h.stateFrame(rev: 11, phase: "selecting", spreadId: nil))
        _ = await h.waitUntil { h.model.pair.phase == .selecting }
        XCTAssertTrue(h.model.pair.openWork(
            folder: "Works/Missing",
            page: PairPageRef(folder: "Works/Missing", name: "q1.png")))
        _ = await h.waitForSent("OPEN_WORK")

        // The resolver failed: ERROR + current STATE, with the old
        // workEpoch/manifestVersion intact. Browse is still open.
        h.emit(["v": 1, "type": "ERROR", "sessionId": "s1",
                "code": "not_found"])
        h.emit(h.stateFrame(rev: 12, epoch: 1, mv: 1,
                            phase: "selecting", spreadId: nil))

        let before = h.frames("SET_ACTIVITY").count
        h.model.scenePhaseChanged(.background)
        _ = await h.waitUntil {
            h.frames("SET_ACTIVITY").count >= before + 1
        }
        h.model.scenePhaseChanged(.active)
        _ = await h.waitUntil {
            h.frames("SET_ACTIVITY").count >= before + 3
        }
        let states = h.frames("SET_ACTIVITY").compactMap {
            ($0["payload"] as? [String: Any])?["state"] as? String
        }
        XCTAssertEqual(Array(states.suffix(3)),
                       ["suspended", "active", "selecting"],
                       "a failed load must not close shared browse")
    }

    // MARK: - C30

    func testAClosedReaderIgnoresAShift() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .follower, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10, epoch: 1,
            offset: 0, leaderSide: "left")
        XCTAssertTrue(h.model.showsPairedReader)
        h.model.suppressPairedReader()
        XCTAssertFalse(h.model.showsPairedReader)
        XCTAssertEqual(h.model.pairSuppressedEpoch, 1)
        XCTAssertEqual(h.model.pairSuppressedOffset, 0)

        // One-spread shift (epoch+1, offset changed): same book — stay shut.
        h.emit(h.stateFrame(rev: 11, epoch: 2, spreadId: "s0",
                            offset: 1, leaderSide: "left"))
        _ = await h.waitUntil {
            h.model.pair.lastState?.workEpoch == 2
        }
        XCTAssertFalse(h.model.showsPairedReader)
        XCTAssertFalse(h.model.pair.pairedReaderOpen)
        XCTAssertEqual(h.model.pairSuppressedEpoch, 2)
        XCTAssertEqual(h.model.pairSuppressedOffset, 1)

        // Another change that is not a one-spread flip: another book — open.
        h.emit(h.stateFrame(rev: 12, epoch: 3, spreadId: "s0",
                            offset: 1, leaderSide: "left"))
        let reopened = await h.waitUntil {
            h.model.pair.lastState?.workEpoch == 3 &&
                h.model.showsPairedReader
        }
        XCTAssertTrue(reopened)
        XCTAssertTrue(h.model.pair.pairedReaderOpen)
    }
}
