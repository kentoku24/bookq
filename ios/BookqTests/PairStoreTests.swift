import BookqCore
import Foundation
import Testing
@testable import Bookq

/// Two devices with one book: what this one says, and what it makes of what it
/// is told.
@MainActor
@Suite struct PairStoreTests {
    private final class Drawer { var member: PairStore.Member? }

    private let exchange = Exchange(), drawer = Drawer()
    private let store: PairStore
    private let folder = LibraryPath("作品A/第1話")

    init() { store = Self.store(exchange, drawer) }

    private static func store(_ e: Exchange, _ d: Drawer, window: Double = 300) -> PairStore {
        PairStore(url: URL(string: "ws://test/ws/reader-sync")!, token: { "tok" }, transport: { e.open() },
                  load: { d.member }, save: { d.member = $0 }, window: window)
    }

    private func pair(as role: PairRole = .leader, _ s: PairStore? = nil) async throws { try await exchange.pair(s ?? store, as: role) }
    private func read(as role: PairRole = .leader, _ s: PairStore? = nil) async throws { try await exchange.read(s ?? store, as: role) }
    private func payload(_ request: [String: Any]) -> [String: Any] { request["payload"] as? [String: Any] ?? [:] }

    // MARK: Coming together

    @Test func whoeverCreatesAPairGetsACodeToGiveAway() async throws {
        let entry = Task { try await store.create() }
        #expect(await exchange.opened(1))
        #expect(store.status == .connecting)
        await exchange.say(["type": "HELLO"])
        let r = try await exchange.next("CREATE")
        #expect(payload(r)["features"] as? [String] == ["pair-lifecycle-v1"])
        var d = Exchange.place()
        d["invite"] = ["inviteEpoch": 1, "inviteVersion": 1, "state": "open", "expiresInSec": 300, "code": "123456", "guestToken": "gt"]
        await exchange.accept(r, d)
        try await entry.value
        #expect(store.status == .waiting && store.role == .leader)
        #expect(store.code == "123456" && store.guestToken == "gt")
        #expect(drawer.member?.memberId == "m1")
    }

    /// An invitation is used once, and a later one counts whatever arrives
    /// afterwards.
    @Test func invitationsFollowTheirVersions() async throws {
        try await pair()
        func invite(_ version: Int, _ state: String, _ code: String?) async {
            let code: Any = code ?? NSNull()
            await exchange.say(["type": "INVITE", "sessionId": "s1", "invite": [
                "inviteEpoch": 1, "inviteVersion": version, "state": state, "expiresInSec": 300, "code": code, "guestToken": code]])
        }
        await invite(1, "open", "111111")
        #expect(await until(within: 5) { store.code == "111111" })
        await invite(3, "open", "333333")
        await invite(2, "closed", nil)
        try await exchange.isSettled()
        #expect(store.code == "333333")
        await invite(4, "closed", nil)
        #expect(await until(within: 5) { store.code == nil && store.guestToken == nil })
    }

    @Test func whoeverHasTheCodeIsLetIn() async throws {
        try await pair()
        await exchange.say(["type": "JOIN_REQUEST", "sessionId": "s1", "memberId": "m2", "name": "iPad"])
        #expect(payload(try await exchange.next("APPROVE"))["memberId"] as? String == "m2")
    }

    @Test func aWrongCodeIsToldApartFromADeadLine() async throws {
        let join = Task { try await store.join(code: "654321") }
        #expect(await exchange.opened(1))
        await exchange.say(["type": "HELLO"])
        await exchange.refuse(try await exchange.next("JOIN"), "bad_code")
        await #expect(throws: PairError.refused("bad_code")) { try await join.value }
        #expect(store.status == .idle && store.member == nil && store.trouble == "bad_code")

        let again = Task { try await store.join(code: "654321") }
        #expect(await exchange.opened(2))
        await exchange.lines.last!.cut()
        await #expect(throws: PairError.disconnected) { try await again.value }
        #expect(store.status == .idle)
    }

    @Test func whatIsNoCodeIsNotSent() async throws {
        await #expect(throws: PairError.refused("bad_code")) { try await store.join(code: "12345") }
        await #expect(throws: PairError.refused("bad_code")) { try await store.join(code: "１２３４５６") }
        #expect(exchange.lines.isEmpty)
    }

    /// Several of one's own devices wait: the reader picks one.
    @Test func amongSeveralTheReaderPicks() async throws {
        let first = Task { try await store.match() }
        #expect(await exchange.opened(1))
        await exchange.say(["type": "HELLO"])
        let r = try await exchange.next("MATCH")
        #expect(payload(r)["pick"] == nil)
        await exchange.accept(r, ["ambiguous": true, "candidates": [["id": "a", "leaderName": "居間", "ageSec": 4], ["id": "b", "leaderName": "", "ageSec": 9]]])
        try await first.value
        #expect(store.status == .idle && store.member == nil)
        #expect(store.candidates == [.init(id: "a", name: "居間", age: 4), .init(id: "b", name: "", age: 9)])

        let second = Task { try await store.match(store.candidates[1]) }
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        let p = try await exchange.next("MATCH")
        #expect(payload(p)["pick"] as? String == "b")
        await exchange.accept(p, Exchange.place(.follower))
        try await second.value
        // The other one has to let it in, as with a code.
        #expect(store.role == .follower && store.status == .pending && store.candidates.isEmpty)
        await exchange.say(Exchange.state(1, "selecting", epoch: 0, version: 0, spread: nil))
        #expect(await until(within: 5) { store.isPaired })
    }

    /// Whoever tries something else is not told that the first thing failed.
    @Test func anotherAttemptReplacesTheFirst() async throws {
        let join = Task { try await store.join(code: "123456") }
        #expect(await exchange.opened(1))
        await exchange.say(["type": "HELLO"])
        _ = try await exchange.next("JOIN")
        let create = Task { try await store.create() }
        await #expect(throws: CancellationError.self) { try await join.value }
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("CREATE"), Exchange.place())
        try await create.value
        #expect(store.member?.memberId == "m1")
    }

    // MARK: The book

    @Test func eachShowsItsOwnSide() async throws {
        try await read()
        #expect(store.projection == PairProjection(spreadIndex: 0, spreadTotal: 2, ref: PairPageRef(folder: folder, name: "p1.png"), chapterFolder: folder))
        var s = Exchange.state(6, "reading")
        s["leaderSide"] = "left"
        await exchange.say(s)
        #expect(await until(within: 5) { store.projection?.ref?.name != "p1.png" })
    }

    /// The state may come before the table it speaks of.
    @Test func thePageWaitsForItsTable() async throws {
        try await pair()
        await exchange.say(Exchange.state(5, "reading"))
        #expect(await until(within: 5) { store.phase == .reading })
        #expect(store.projection == nil)
        await exchange.sendTable()
        #expect(await until(within: 5) { store.projection?.spreadIndex == 0 })
    }

    @Test func whatIsOldNewsChangesNothing() async throws {
        try await read()
        await exchange.say(Exchange.state(4, "reading", spread: "s1"))
        await exchange.say(Exchange.state(6, "reading", spread: "s1"))
        #expect(await until(within: 5) { store.projection?.spreadIndex == 1 })
        await exchange.say(Exchange.state(5, "paused", spread: "s0"))
        await exchange.say(["type": "PING", "seq": 7])
        #expect(try await exchange.next("PONG")["seq"] as? Int == 7)
        #expect(store.projection?.spreadIndex == 1 && store.phase == .reading)
    }

    @Test func aDamagedTableIsNotUsed() async throws {
        try await pair()
        await exchange.sendTable(digest: "sha256:wrong")
        #expect(await until(within: 5) { store.trouble == "manifest_error" })
        #expect(store.manifest == nil)
        #expect(await exchange.heard("READY").isEmpty)
    }

    @Test func turningIsAskedForNotDone() async throws {
        try await read()
        #expect(store.turn(1))
        let r = try await exchange.next("TURN"), p = payload(r)
        #expect(p["delta"] as? Int == 1 && p["crossChapter"] as? Bool == true)
        #expect(p["fromChapter"] as? String == folder.raw && p["manifestVersion"] as? Int == 1)
        #expect(r["workEpoch"] as? Int == 1)
        #expect(store.projection?.spreadIndex == 0)

        #expect(store.go(to: PairPageRef(folder: folder, name: "p2.png")))
        #expect(payload(try await exchange.next("GOTO"))["page"] as? [String: String] == ["folder": folder.raw, "name": "p2.png"])
        #expect(store.setOffset(0))
        #expect(payload(try await exchange.next("SET_OFFSET"))["offset"] as? Int == 0)
        #expect(store.swapSides())
        #expect(payload(try await exchange.next("SWAP_SIDES"))["leaderSide"] as? String == "left")
    }

    @Test func nothingMovesUnlessBothRead() async throws {
        try await pair()
        #expect(!store.turn(1) && !store.go(to: PairPageRef(folder: LibraryPath("x"), name: "y")) && !store.setOffset(0) && !store.swapSides())
    }

    /// Someone who was removed must not be able to go on turning pages.
    @Test func onlyWhatMovesTheBookCarriesTheMark() async throws {
        try await read()
        await exchange.say(["type": "MEMBER_EPOCH", "sessionId": "s1", "memberEpoch": 1, "relayEpoch": "relay-1"])
        try await exchange.isSettled()
        store.turn(1)
        #expect(payload(try await exchange.next("TURN"))["relayEpoch"] as? String == "relay-1")
        let remove = Task { try await store.removePeer() }
        let kick = try await exchange.next("KICK")
        #expect(payload(kick) as? [String: String] == ["memberId": "m2"])
        await exchange.accept(kick)
        try await remove.value
        // A round this device was not told of yet.
        var s = Exchange.state(6, "reading")
        s["memberEpoch"] = 2
        await exchange.say(s)
        #expect(await until(within: 5) { store.state?.revision == 6 })
        store.turn(1)
        #expect(payload(try await exchange.next("TURN"))["relayEpoch"] == nil)
    }

    // MARK: Which book

    @Test func theLeaderPicksTheBook() async throws {
        try await read()
        #expect(store.open(PairPageRef(folder: LibraryPath("作品B"), name: "p3.png")))
        let r = try await exchange.next("OPEN_WORK"), p = payload(r)
        #expect(p["folder"] as? String == "作品B" && p["auto"] == nil)
        #expect(p["page"] as? [String: String] == ["folder": "作品B", "name": "p3.png"])
    }

    @Test func theFollowerDoesNot() async throws {
        try await read(as: .follower)
        #expect(!store.open(PairPageRef(folder: LibraryPath("作品B"), name: "p3.png")))
        store.browse(true)
        try await exchange.isSettled()
        #expect(await exchange.heard("OPEN_WORK").isEmpty)
        #expect(await exchange.heard("SET_ACTIVITY").isEmpty)
    }

    /// Hidden works do not exist, for the other device neither.
    @Test func hiddenWorksAreNotSent() async throws {
        store.isConcealed = { $0.root.raw == "隠し" }
        store.firstPage = { PairPageRef(folder: LibraryPath("隠し/1.zip"), name: "1.jpg") }
        try await read()
        #expect(!store.open(PairPageRef(folder: LibraryPath("隠し/1.zip"), name: "1.jpg")))
        try await exchange.isSettled()
        #expect(await exchange.heard("OPEN_WORK").isEmpty)
    }

    @Test func aNewPairStartsWithTheBookReadLast() async throws {
        store.firstPage = { PairPageRef(folder: LibraryPath("作品A"), name: "p9.png") }
        try await pair()
        let p = payload(try await exchange.next("OPEN_WORK"))
        #expect(p["folder"] as? String == "作品A" && p["auto"] as? Bool == true)
        await exchange.say(Exchange.state(2, "selecting", epoch: 0, version: 0, spread: nil))
        try await exchange.isSettled()
        #expect(await exchange.heard("OPEN_WORK").count == 1)
        // The other one leaves before it is open. The next one gets it, too.
        await exchange.say(["type": "ERROR", "sessionId": "s1", "code": "load_cancelled"])
        await exchange.say(Exchange.state(3, "waiting", epoch: 0, version: 0, spread: nil))
        try await exchange.isSettled()
        #expect(store.trouble == nil && store.status == .waiting)
        await exchange.say(Exchange.state(4, "selecting", epoch: 0, version: 0, spread: nil))
        #expect(payload(try await exchange.next("OPEN_WORK"))["folder"] as? String == "作品A")
    }

    @Test func theFirstBookIsNotForgottenWhenTheLineBreaks() async throws {
        var asked = 0
        store.firstPage = {
            asked += 1
            if asked == 1 { try? await Task.sleep(for: .milliseconds(300)) }
            return PairPageRef(folder: LibraryPath("作品A"), name: "p9.png")
        }
        try await pair()
        await exchange.lines.last!.cut()
        try await exchange.resume()
        await exchange.say(Exchange.state(2, "selecting", epoch: 0, version: 0, spread: nil))
        #expect(payload(try await exchange.next("OPEN_WORK"))["folder"] as? String == "作品A")
        #expect(asked == 2)
    }

    /// The server did not take what was said with the old mark, and does not
    /// ask again.
    @Test func whoeverIsReadySaysSoAgainWithTheNewMark() async throws {
        try await read()
        await exchange.say(["type": "MEMBER_EPOCH", "sessionId": "s1", "memberEpoch": 1, "relayEpoch": "relay-1"])
        let again = try await exchange.next("READY")
        #expect(payload(again)["relayEpoch"] as? String == "relay-1" && again["workEpoch"] as? Int == 1)
        await exchange.say(["type": "MEMBER_EPOCH", "sessionId": "s1", "memberEpoch": 1, "relayEpoch": "relay-1"])
        try await exchange.isSettled()
        #expect(await exchange.heard("READY").count == 2)
    }

    /// The server says what went wrong, and right after that how things stand.
    @Test func aBookThatCannotBeOpenedIsNotPassedOver() async throws {
        try await read()
        let owner = Drawer()
        var told: [String] = []
        store.failed.listen(owner) { told.append($0) }
        store.open(PairPageRef(folder: LibraryPath("作品B"), name: "p3.png"))
        await exchange.accept(try await exchange.next("OPEN_WORK"))
        await exchange.say(["type": "ERROR", "sessionId": "s1", "code": "broken_archive"])
        await exchange.say(Exchange.state(8, "reading"))
        #expect(await until(within: 5) { store.state?.revision == 8 })
        #expect(store.trouble == "broken_archive" && told == ["broken_archive"])
        store.open(PairPageRef(folder: LibraryPath("作品C"), name: "p3.png"))
        #expect(store.trouble == nil)
        await exchange.refuse(try await exchange.next("OPEN_WORK"), "not_leader")
        #expect(await until(within: 5) { told == ["broken_archive", "not_leader"] })
    }

    // MARK: Away and back

    private func activities() async -> [String] { await exchange.heard("SET_ACTIVITY").compactMap { payload($0)["state"] as? String } }

    /// To the server, a leader who comes back is not looking for a book.
    @Test func whoeverWasLookingForABookGoesOnLooking() async throws {
        try await read()
        store.browse(true)
        await exchange.say(Exchange.state(6, "selecting"))
        #expect(await until(within: 5) { store.phase == .selecting && store.projection == nil })
        store.active(false)
        await exchange.say(Exchange.state(7, "paused"))
        #expect(await until(within: 5) { store.phase == .paused })
        store.active(true)
        #expect(await until(within: 5) { await activities() == ["selecting", "suspended", "active", "selecting"] })
        await exchange.say(Exchange.state(8, "reading"))
        await exchange.say(Exchange.state(9, "selecting"))
        #expect(await until(within: 5) { store.state?.revision == 9 })
        store.browse(false)
        #expect(await until(within: 5) { await activities().last == "active" })
        await exchange.say(Exchange.state(10, "reading"))
        #expect(await until(within: 5) { store.projection?.spreadIndex == 0 })
    }

    /// The page stays while the line is taken up again.
    @Test func aBrokenLineIsTakenUpAgain() async throws {
        try await read()
        await exchange.lines.last!.cut()
        #expect(await until(within: 5) { store.isReconnecting })
        #expect(store.projection != nil && store.phase == .reading && !store.turn(1))
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        let r = try await exchange.next("RESUME")
        #expect(r["sessionId"] as? String == "s1")
        #expect(payload(r)["memberId"] as? String == "m1" && payload(r)["resumeToken"] as? String == "key")
        await exchange.accept(r, Exchange.place())
        #expect(await until(within: 5) { store.isPaired })
        await exchange.say(Exchange.state(7, "loading", spread: "s1"))
        // The server sends the table again, and waits to hear that it came.
        await exchange.sendTable()
        _ = try await exchange.next("READY")
        #expect(await until(within: 5) { store.projection?.spreadIndex == 1 })
        #expect(await exchange.heard("READY").count == 2)
    }

    /// The server takes whoever comes back for present (#216).
    @Test func whoeverIsAwayStaysAwayOnTheNewLine() async throws {
        try await read()
        store.active(false)
        #expect(await until(within: 5) { await activities() == ["suspended"] })
        await exchange.lines.last!.cut()
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place())
        #expect(await until(within: 5) { await activities() == ["suspended", "suspended"] })
    }

    @Test func whoeverCameBackMeanwhileIsNotAway() async throws {
        try await read()
        store.active(false)
        await exchange.lines.last!.cut()
        #expect(await exchange.opened(2))
        store.active(true)
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place())
        #expect(await until(within: 5) { store.isPaired })
        try await exchange.isSettled()
        #expect(await activities() == ["suspended"])
    }

    /// Nobody has come in the meantime: the code must stay on screen.
    @Test func whoeverWaitedWhenItBrokeGoesOnWaiting() async throws {
        let entry = Task { try await store.create() }
        #expect(await exchange.opened(1))
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("CREATE"), Exchange.place())
        try await entry.value
        await exchange.say(Exchange.state(1, "waiting", epoch: 0, version: 0, spread: nil))
        #expect(await until(within: 5) { store.phase == .waiting })
        await exchange.lines.last!.cut()
        try await exchange.resume()
        #expect(await until(within: 5) { !store.isReconnecting })
        #expect(store.status == .waiting)
        await exchange.say(Exchange.state(2, "selecting", epoch: 0, version: 0, spread: nil))
        #expect(await until(within: 5) { store.isPaired })
    }

    @Test func whoeverWasLookingWhenItBrokeGoesOnLooking() async throws {
        try await read()
        store.browse(true)
        await exchange.say(Exchange.state(6, "selecting"))
        #expect(await until(within: 5) { store.phase == .selecting })
        await exchange.lines.last!.cut()
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place())
        #expect(await until(within: 5) { await activities() == ["selecting", "selecting"] })
    }

    /// The server may notice later than this device that the line is gone.
    @Test func aPlaceThatStillSeemsTakenIsAskedForAgain() async throws {
        try await read()
        await exchange.lines.last!.cut()
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.refuse(try await exchange.next("RESUME"), "resume_in_use")
        #expect(await exchange.opened(3))
        #expect(store.isReconnecting && store.projection != nil && drawer.member != nil)
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place())
        #expect(await until(within: 5) { store.isPaired })
    }

    @Test func aPairThatIsGoneIsOver() async throws {
        try await read()
        await exchange.lines.last!.cut()
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.refuse(try await exchange.next("RESUME"), "bad_resume")
        #expect(await until(within: 5) { store.status == .ended("session_lost") })
        #expect(drawer.member == nil && store.projection == nil)
    }

    @Test func theServerHoldsAPlaceForSomeTimeOnly() async throws {
        let s = Self.store(exchange, drawer, window: 0.05)
        try await read(s)
        await exchange.lines.last!.cut()
        #expect(await until(within: 5) { s.status == .ended("resume_expired") })
        #expect(drawer.member == nil && exchange.lines.count == 1)
    }

    private func read(_ s: PairStore) async throws { try await read(as: .leader, s) }

    // MARK: Over launches

    @Test func thePairOutlivesTheApp() async throws {
        drawer.member = .init(sessionId: "s1", memberId: "m2", role: .follower, resumeToken: "key")
        store.resumeAtLaunch()
        #expect(await exchange.opened(1))
        #expect(store.status == .connecting)
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place(.follower))
        #expect(await until(within: 5) { store.isPaired })
        #expect(store.role == .follower)
        // Closing it here leaves the place at the server.
        store.close()
        #expect(store.status == .idle && drawer.member != nil)
        #expect(await until(within: 5) { await exchange.lines[0].isClosed })
        #expect(await exchange.heard("LEAVE").isEmpty)
    }

    /// Nobody asked for it, so nobody has to know.
    @Test func aPairOfLongAgoGoesQuietly() async throws {
        drawer.member = .init(sessionId: "s1", memberId: "m2", role: .follower, resumeToken: "key")
        store.resumeAtLaunch()
        #expect(await exchange.opened(1))
        await exchange.say(["type": "HELLO"])
        await exchange.refuse(try await exchange.next("RESUME"), "bad_resume")
        #expect(await until(within: 5) { store.status == .idle })
        #expect(drawer.member == nil && store.trouble == nil)
    }

    // MARK: Going apart

    @Test func leavingIsSaidBeforeTheLineCloses() async throws {
        try await read()
        store.leave()
        #expect(store.status == .idle && store.member == nil && drawer.member == nil && store.projection == nil)
        #expect(try await exchange.next("LEAVE")["sessionId"] as? String == "s1")
        #expect(await until(within: 2) { await exchange.lines[0].isClosed })
    }

    /// Before the answer the server does not know who leaves, and the other
    /// device would wait for nobody.
    @Test func leavingWaitsForTheAnswer() async throws {
        let create = Task { try await store.create() }
        #expect(await exchange.opened(1))
        await exchange.say(["type": "HELLO"])
        let r = try await exchange.next("CREATE")
        store.leave()
        await #expect(throws: CancellationError.self) { try await create.value }
        #expect(store.status == .idle)
        #expect(await exchange.heard("LEAVE").isEmpty)
        await exchange.accept(r, Exchange.place())
        #expect(try await exchange.next("LEAVE")["sessionId"] as? String == "s1")
        #expect(await until(within: 2) { await exchange.lines[0].isClosed })
        #expect(store.status == .idle && store.member == nil && drawer.member == nil)
    }

    /// The old pair says goodbye; that must not end the new one.
    @Test func aNewPairIsNotEndedByTheOldOne() async throws {
        try await read()
        store.leave()
        let create = Task { try await store.create() }
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("CREATE"), Exchange.place())
        try await create.value
        #expect(await until(within: 5) { await exchange.lines[0].isClosed })
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.status == .waiting && drawer.member != nil)
        #expect(await !exchange.lines[1].isClosed)
    }

    /// The other one would wait for five minutes. It is said on a line of its
    /// own, whatever happens here in the meantime.
    @Test func leavingWithoutALineIsSaidLater() async throws {
        var key: String? = "tok"
        let s = PairStore(url: URL(string: "ws://test/ws/reader-sync")!, token: { key }, transport: { [exchange] in exchange.open() },
                          load: { nil }, save: { [drawer] in drawer.member = $0 })
        try await read(s)
        await exchange.lines.last!.cut()
        #expect(await until(within: 5) { s.isReconnecting })
        s.leave()
        // Signed out.
        key = nil
        s.close()
        #expect(s.status == .idle && drawer.member == nil)
        try #require(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        let r = try await exchange.next("RESUME")
        #expect(payload(r)["resumeToken"] as? String == "key" && payload(r)["features"] as? [String] == ["pair-lifecycle-v1"])
        await exchange.refuse(r, "resume_in_use")
        try #require(await exchange.opened(3))
        #expect(await until(within: 5) { await exchange.lines[2].token == "tok" })
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place())
        #expect(try await exchange.next("LEAVE")["sessionId"] as? String == "s1")
        #expect(await until(within: 5) { await exchange.lines[2].isClosed })
        #expect(s.status == .idle && s.member == nil)
        try await Task.sleep(for: .milliseconds(1300))
        #expect(exchange.lines.count == 3)
    }

    /// The line is dead, and nobody has noticed yet.
    @Test func leavingOnASilentLineIsSaidOnAnother() async throws {
        try await read()
        store.heardAt = Date(timeIntervalSinceNow: -10)
        store.leave()
        #expect(store.status == .idle)
        try #require(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place())
        #expect(await until(within: 5) { await exchange.heard("LEAVE").count == 2 })
    }

    /// There is no place left to give up.
    @Test func leavingAPairThatIsGoneEndsThere() async throws {
        try await read()
        await exchange.lines.last!.cut()
        #expect(await until(within: 5) { store.isReconnecting })
        store.leave()
        try #require(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.refuse(try await exchange.next("RESUME"), "bad_resume")
        try await Task.sleep(for: .milliseconds(1300))
        #expect(exchange.lines.count == 2)
        #expect(await exchange.heard("LEAVE").isEmpty)
    }

    @Test func theOtherOneMayLeave() async throws {
        try await read(as: .follower)
        await exchange.say(["type": "END", "sessionId": "s0", "reason": "left"])
        try await exchange.isSettled()
        #expect(store.isPaired)
        await exchange.say(["type": "END", "sessionId": "s1", "reason": "left"])
        #expect(await until(within: 5) { store.status == .ended("left") })
        #expect(drawer.member == nil && store.projection == nil)
    }

    /// Asked for on a line that is gone, it would never be answered.
    @Test func nothingWaitsForeverForAnAnswer() async throws {
        try await read()
        await exchange.lines.last!.cut()
        #expect(await until(within: 5) { store.isReconnecting })
        await #expect(throws: PairError.disconnected) { try await store.removePeer() }
    }
}
