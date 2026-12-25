import XCTest
@testable import BookqCore

/// Which spreads make up a chapter, and which side of one a device shows.
final class PairModelTests: XCTestCase {

    private func spread(_ id: String, _ ch: String) -> PairSpread {
        PairSpread(id: id, chapterFolder: LibraryPath(ch),
                   right: PairPageRef(folder: LibraryPath(ch), name: "\(id)r.png"),
                   left: PairPageRef(folder: LibraryPath(ch), name: "\(id)l.png"))
    }

    private var table: [PairSpread] {
        [spread("c0s0", "W/ch1"), spread("c0s1", "W/ch1"),
         spread("c1s0", "W/ch2"), spread("c1s1", "W/ch2")]
    }

    // MARK: - chapterRange (chapter-local slider bounds)

    /// chapterRange returns the contiguous chapterFolder run around
    /// index.
    func testChapterRangeFindsRuns() {
        // table: c0s0,c0s1 @ "W/ch1" ; c1s0,c1s1 @ "W/ch2"
        for i in [0, 1] {
            let r = PairModel.chapterRange(in: table, index: i)
            XCTAssertEqual(r?.lo, 0)
            XCTAssertEqual(r?.hi, 1)
        }
        for i in [2, 3] {
            let r = PairModel.chapterRange(in: table, index: i)
            XCTAssertEqual(r?.lo, 2)
            XCTAssertEqual(r?.hi, 3)
        }
    }

    /// Out-of-range → nil; a single-chapter table is one full run;
    /// repeated folder names in non-adjacent runs stay separate.
    func testChapterRangeEdges() {
        XCTAssertNil(PairModel.chapterRange(in: table, index: -1))
        XCTAssertNil(PairModel.chapterRange(in: table, index: 4))
        XCTAssertNil(PairModel.chapterRange(in: [], index: 0))
        let single = [spread("s0", "W/ch1"), spread("s1", "W/ch1")]
        XCTAssertEqual(PairModel.chapterRange(in: single, index: 0)?.hi, 1)
        XCTAssertEqual(PairModel.chapterRange(in: single, index: 1)?.lo, 0)
        // ch1 / ch2 / ch1 — the two ch1 runs must not merge.
        let split = [spread("a", "W/ch1"), spread("b", "W/ch2"),
                     spread("c", "W/ch1")]
        XCTAssertEqual(PairModel.chapterRange(in: split, index: 0)?.hi, 0)
        XCTAssertEqual(PairModel.chapterRange(in: split, index: 2)?.lo, 2)
    }

    // MARK: - project

    /// Leader gets leaderSide, follower the opposite side; ref == nil
    /// renders as a blank (pairedView.js parity).
    func testProjectRolesAndSides() {
        let s = spread("s0", "W/ch1")
        let lead = PairModel.project(spread: s, role: .leader,
                                     leaderSide: .right)
        XCTAssertEqual(lead.side, PairSide.right)
        XCTAssertEqual(lead.ref, s.right)
        let fol = PairModel.project(spread: s, role: .follower,
                                    leaderSide: .right)
        XCTAssertEqual(fol.side, PairSide.left)
        XCTAssertEqual(lead.ref, s.right)
        XCTAssertEqual(fol.ref, s.left)
    }

    /// leaderSide=.left flips both assignments.
    func testProjectSwappedLeaderSide() {
        let s = spread("s0", "W/ch1")
        XCTAssertEqual(PairModel.project(spread: s, role: .leader,
                                         leaderSide: .left).side, PairSide.left)
        XCTAssertEqual(PairModel.project(spread: s, role: .follower,
                                         leaderSide: .left).side, PairSide.right)
    }

    /// A nil left ref projects as blank for the follower (odd trailing
    /// spread — web 'no stale neighbour page' case).
    func testProjectBlankSide() {
        var s = spread("s0", "W/ch1")
        s.left = nil
        let fol = PairModel.project(spread: s, role: .follower,
                                    leaderSide: .right)
        XCTAssertNil(fol.ref)
        XCTAssertEqual(fol.side, PairSide.left)
    }

    // MARK: - PairReaderGate (#216)

    /// The book stays on screen through phases that pass — loading
    /// (SET_OFFSET / OPEN_WORK load the manifest anew) and paused.
    func testReaderGatePresentsTransientPhases() {
        for role in [PairRole.leader, .follower] {
            XCTAssertTrue(PairReaderGate.presents(.reading, to: role, hasBook: true))
            XCTAssertTrue(PairReaderGate.presents(.loading, to: role, hasBook: false))
            XCTAssertTrue(PairReaderGate.presents(.paused, to: role, hasBook: true))
            XCTAssertFalse(PairReaderGate.presents(.waiting, to: role, hasBook: true))
            XCTAssertFalse(PairReaderGate.presents(nil, to: role, hasBook: true))
        }
    }

    /// The leader needs the shelf to find another book.
    func testWhileSelectingOnlyTheFollowerWaitsInTheReader() {
        XCTAssertTrue(PairReaderGate.presents(.selecting, to: .follower, hasBook: false))
        XCTAssertFalse(PairReaderGate.presents(.selecting, to: .leader, hasBook: true))
        // The other one steps away before there is a book.
        XCTAssertTrue(PairReaderGate.presents(.paused, to: .follower, hasBook: false))
        XCTAssertFalse(PairReaderGate.presents(.paused, to: .leader, hasBook: false))
    }

    /// Only a close while `reading` is the leader's browse intent; closing
    /// during loading/paused/selecting must not emit SET_ACTIVITY selecting.
    func testReaderGateCloseSignalsSelectingOnlyWhileReading() {
        XCTAssertTrue(PairReaderGate.closeSignalsSelecting(.reading))
        for ph in [PairPhase.loading, .paused, .selecting, .waiting] {
            XCTAssertFalse(PairReaderGate.closeSignalsSelecting(ph), "\(ph)")
        }
        XCTAssertFalse(PairReaderGate.closeSignalsSelecting(nil))
    }

    // MARK: - What the server says

    /// By epoch first, then by revision. The same one again is not newer.
    func testSnapshotsAreOrdered() throws {
        func state(_ epoch: Int, _ revision: Int) throws -> PairSnapshot {
            try XCTUnwrap(PairSnapshot(wire: ["workEpoch": epoch, "revision": revision, "phase": "reading"]))
        }
        let now = try state(2, 7)
        XCTAssertTrue(now.isNewer(than: nil))
        XCTAssertFalse(now.isNewer(than: now))
        XCTAssertTrue(try state(2, 8).isNewer(than: now))
        XCTAssertTrue(try state(3, 1).isNewer(than: now))
        XCTAssertFalse(try state(1, 9).isNewer(than: now))
        XCTAssertNil(PairSnapshot(wire: ["phase": "reading"]))
    }

    /// Only an open invitation carries secrets, and it carries both.
    func testInvitationsAreAllOrNothing() {
        func invitation(_ state: String, _ code: Any, _ token: Any) -> PairInvitation? {
            PairInvitation(wire: ["inviteEpoch": 1, "inviteVersion": 1, "expiresInSec": 300,
                                  "state": state, "code": code, "guestToken": token])
        }
        XCTAssertEqual(invitation("open", "123456", "gt")?.code, "123456")
        XCTAssertNil(invitation("open", "123456", NSNull()))
        XCTAssertNotNil(invitation("closed", NSNull(), NSNull()))
        XCTAssertNil(invitation("closed", "123456", NSNull()))
        XCTAssertNil(invitation("later", NSNull(), NSNull()))
    }
}
