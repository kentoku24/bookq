import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// Whose pair it is, and how it is left: the saved seat, accounts and
/// servers, and leaving without a line.
@MainActor
final class PairMembershipTests: XCTestCase {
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

    // MARK: The saved seat

    func testANewStoreResumesTheSavedSeat() async throws {
        for role in [PairRole.leader, .follower] {
            let exchange = PairExchange(), clock = ManualClock()
            let key = "test.pair.\(UUID().uuidString)"
            defer { UserDefaults.standard.removeObject(forKey: key) }
            func store() -> PairStore {
                PairStore(url: { URL(string: "ws://test/ws/reader-sync") }, token: { "tok" },
                          transportFactory: { exchange.open() }, persistKey: { key },
                          clock: PairClock(now: { clock.now },
                                           sleep: { try await clock.sleep($0) }))
            }
            var first: PairStore? = store()
            let entry = Task { @MainActor [first] in
                role == .leader ? try await first?.create() : try await first?.join(code: "123456")
            }
            await exchange.accept(
                try await exchange.next(role == .leader ? "CREATE" : "JOIN"),
                PairExchange.seat(role))
            try await entry.value
            await exchange.table(.init())
            await exchange.state(.reading)
            let isReading = await eventually { first?.projection != nil }
            XCTAssertTrue(isReading)
            first = nil

            let second = store()
            let before = exchange.heard.count
            second.bootResume()
            let resume = try await exchange.next("RESUME")
            let said = exchange.heard.dropFirst(before).filter { $0.line == resume.line }
            XCTAssertEqual(said.first?.type, "RESUME", "\(role)")
            XCTAssertEqual(resume.frame["sessionId"] as? String, "s1", "\(role)")
            XCTAssertEqual(resume.payload["memberId"] as? String,
                           role == .leader ? "m1" : "m2", "\(role)")
            XCTAssertEqual(resume.payload["resumeToken"] as? String,
                           "token-of-\(role.rawValue)", "\(role)")
            await exchange.accept(resume, PairExchange.seat(role))
            await exchange.state(.reading)
            let isBack = await eventually { second.isLive }
            XCTAssertTrue(isBack, "\(role)")
            XCTAssertEqual(second.role, role)
            second.disconnect()
        }
    }

    func testAnotherAccountNeverResumesThePair() async throws {
        try await bench.startReading(as: .leader)
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .login)
        await settle()
        XCTAssertEqual(exchange.heard("LEAVE").count, 0, "the seat is kept")

        bench.signIn("b@x.jp")
        await settle()
        await bench.pass(10)
        XCTAssertEqual(exchange.heard("RESUME").count, 0)
        XCTAssertEqual(pair.status, .idle)
        XCTAssertFalse(model.showsPairedReader)

        model.sessionDidExpire()
        bench.signIn("a@x.jp")
        try await bench.acceptResume()
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertEqual(exchange.heard("RESUME").count, 1)
        XCTAssertEqual(pair.role, .leader)
    }

    /// The book a follower read alone and the seat go by the same account.
    func testTheNextAccountGetsNeitherBookNorSeat() async throws {
        /// As `AuthManager` ends a session: the user goes first.
        func expire() {
            model.auth.logout()
            model.auth.onSessionExpired?()
            XCTAssertEqual(model.phase, .login)
        }
        try await bench.startReading(as: .follower)
        model.openWork("Other")
        expire()
        XCTAssertNotNil(model.openReader)

        bench.signIn("b@x.jp")
        await settle()
        XCTAssertNil(model.openReader)
        XCTAssertFalse(pair.soloReaderIsUp)
        XCTAssertEqual(exchange.heard("RESUME").count, 0)

        expire()
        bench.signIn("a@x.jp")
        try await bench.acceptResume()
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertNil(model.openReader)
        XCTAssertTrue(model.showsPairedReader)
    }

    /// The app starts with a sign-in the server turns down, and there is no
    /// network to renew it. The book opened meanwhile, by now in its second
    /// volume, and the seat wait for the same person.
    func testALaunchThatEndsAtTheSignInKeepsBookAndSeat() async throws {
        try await bench.startReading(as: .follower)
        let volumes = ["A", "B"].map { name -> [String: Any] in
            ["name": name, "type": "folder",
             "children": (1...2).map { ["name": "p\($0).png", "type": "image"] }]
        }
        let tree = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [
            ["name": "S", "type": "folder", "children": volumes],
        ]])
        let gate = AsyncGate(), png = PairBench.pagePNG
        StubURLProtocol.asyncHandler = { request in
            switch request.url?.path {
            case "/api/v1/tree":
                return tree
            case "/api/v1/version":
                await gate.wait()
                return .init(status: 401, body: Data())
            default:
                return PairBench.answer(request, hidden: [], page: 200, png: png)
            }
        }
        StubURLProtocol.isUnanswered = { $0.url?.path == "/api/v1/auth/token" }
        StubURLProtocol.requests = []
        let launch = Task { await bench.relaunch() }
        let isProbing = await eventually { StubURLProtocol.hits(path: "api/v1/version") > 0 }
        XCTAssertTrue(isProbing)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNotNil(bench.savedSeat)

        await model.library?.load()
        model.online.reportSuccess()
        model.openWork("S/A")
        XCTAssertEqual(model.openReader, .solo(path: "S/A", fromStart: false))
        let suite = "PairMembershipTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = ReaderSession(path: "S/A", deps: .init(model: model),
                                   prefs: ReaderPreferences(defaults: defaults))
        await reader.load(viewport: CGSize(width: 390, height: 844))
        reader.turn(.next)
        reader.turn(.next)
        XCTAssertEqual(reader.chapterTitle, "B")

        gate.resume()
        await launch.value
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 1)
        XCTAssertEqual(model.phase, .login)
        XCTAssertEqual(model.openReader, .solo(path: "S/B", fromStart: false))
        XCTAssertNotNil(bench.savedSeat)
        XCTAssertEqual(exchange.heard("RESUME", "LEAVE").count, 0)
        reader.close()

        StubURLProtocol.isUnanswered = nil
        StubURLProtocol.asyncHandler = nil
        bench.signIn("a@x.jp")
        XCTAssertEqual(model.openReader, .solo(path: "S/B", fromStart: false))
        try await bench.acceptResume()
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertEqual(pair.role, .follower)
    }

    // MARK: Leaving

    func testSigningOutLeavesThePair() async throws {
        for isServerSwitch in [false, true] {
            await startOver()
            try await bench.startReading(as: .leader)
            XCTAssertNotNil(bench.savedSeat)
            if isServerSwitch {
                // The screens store the new address first, then report it.
                model.config.serverURLString = "https://elsewhere-\(UUID().uuidString).test"
                model.serverURLChanged()
            } else {
                model.logout()
            }
            XCTAssertNil(bench.savedSeat, "switch \(isServerSwitch)")
            XCTAssertNil(pair.member, "switch \(isServerSwitch)")
            let isSaid = await eventually { self.exchange.heard.last?.type == "CLOSED" }
            XCTAssertTrue(isSaid, "switch \(isServerSwitch)")
            XCTAssertEqual(exchange.heard.suffix(2).map(\.type), ["LEAVE", "CLOSED"],
                           "switch \(isServerSwitch)")
            XCTAssertEqual(exchange.heard("LEAVE").count, 1, "switch \(isServerSwitch)")

            model.config.serverURLString = bench.server
            if isServerSwitch { model.serverURLChanged() }
            bench.signIn("a@x.jp")
            await settle()
            await bench.pass(10)
            XCTAssertEqual(exchange.heard("RESUME").count, 0, "switch \(isServerSwitch)")
            XCTAssertFalse(model.showsPairedReader, "switch \(isServerSwitch)")
        }
    }

    func testThePairCanBeLeftWhileReconnecting() async throws {
        StubURLProtocol.failWith = .notConnectedToInternet
        model.online.reportFail()
        XCTAssertFalse(model.online.isOnline)
        XCTAssertFalse(model.canOpenPairSheet, "there is nothing to leave")

        await startOver()
        try await bench.startReading(as: .follower)
        await bench.cut()
        StubURLProtocol.failWith = .notConnectedToInternet
        model.online.reportFail()
        XCTAssertFalse(model.online.isOnline)
        XCTAssertTrue(model.canOpenPairSheet)
        XCTAssertTrue(model.pairSheetItems.contains(.leave))
        XCTAssertEqual(PairSheetItem.leave.rawValue, "ペアを解除")
    }

    func testLeavingWithoutALineIsSaidOnAnother() async throws {
        try await bench.startReading(as: .leader)
        exchange.isDown = true
        await bench.cut()
        let lost = exchange.lines.count

        pair.leave()
        XCTAssertEqual(pair.status, .ended(reason: "left"), "at once")
        XCTAssertNil(model.notice, "nobody is told what they just did")
        XCTAssertNil(bench.savedSeat)
        let isTried = await eventually { self.exchange.lines.count == lost + 1 }
        XCTAssertTrue(isTried)
        exchange.isDown = false
        await bench.pass(2)
        let resume = try await exchange.next("RESUME")
        XCTAssertEqual(resume.line, lost + 1, "the second try")
        XCTAssertEqual(resume.payload["resumeToken"] as? String, "token-of-leader")
        await settle()
        XCTAssertEqual(exchange.heard("LEAVE").count, 0, "not before it is bound")

        await exchange.accept(resume, PairExchange.seat(.leader))
        let isLeft = await eventually { self.exchange.heard.last?.type == "CLOSED" }
        XCTAssertTrue(isLeft)
        let said = exchange.heard.filter { $0.line == resume.line }
        XCTAssertEqual(said.map(\.type), ["RESUME", "LEAVE", "CLOSED"])
        XCTAssertEqual(said[1].frame["sessionId"] as? String, "s1")
        await bench.pass(30)
        XCTAssertEqual(exchange.lines.count, lost + 2)
        XCTAssertEqual(pair.status, .ended(reason: "left"))
    }

    /// The line takes the seat, but breaks under the LEAVE. The other device
    /// has heard nothing, so it is said again on the next line.
    func testALeaveThatDidNotGetOutIsSaidAgain() async throws {
        for lost in ["RESUME", "LEAVE"] {
            await startOver()
            try await bench.startReading(as: .leader)
            exchange.isDown = true
            await bench.cut()
            let before = exchange.lines.count
            pair.leave()
            let isTried = await eventually { self.exchange.lines.count == before + 1 }
            XCTAssertTrue(isTried, lost)
            exchange.isDown = false
            exchange.losesNext = lost
            await bench.pass(2)
            if lost == "LEAVE" {
                await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(.leader))
            }
            let isGivenUp = await eventually {
                self.exchange.heard.last?.type == "CLOSED"
                    && self.exchange.heard.last?.line == before + 1
            }
            XCTAssertTrue(isGivenUp, lost)
            XCTAssertEqual(exchange.heard("LEAVE").count, 0, lost)

            await bench.pass(3)
            let resume = try await exchange.next("RESUME")
            XCTAssertEqual(resume.line, before + 2, lost)
            await exchange.accept(resume, PairExchange.seat(.leader))
            let isLeft = await eventually {
                self.exchange.heard.filter { $0.line == resume.line }.map(\.type)
                    == ["RESUME", "LEAVE", "CLOSED"]
            }
            XCTAssertTrue(isLeft, lost)
            await bench.pass(30)
            XCTAssertEqual(exchange.lines.count, before + 3, "\(lost): said once")
        }
    }

    /// That takes a line that says so. Closed before the LEAVE it has no
    /// connection either, and must not keep quiet about it.
    func testNothingIsSentOnAClosedLine() async {
        let line = PairSocket()
        await line.closeSocket()
        do {
            try await line.send("{}")
            XCTFail("sent")
        } catch {}
    }

    /// The LEAVE of the last pair is still on its way when the next pair
    /// begins. It must not end that one.
    func testALateLeaveSparesTheNextPair() async throws {
        try await bench.startReading(as: .leader)
        let old = try XCTUnwrap(exchange.lines.last)
        await old.hold("LEAVE")
        pair.leave()
        await settle()
        let isHeld = await old.isHolding
        XCTAssertTrue(isHeld)

        try await bench.enterPair(as: .leader)
        await exchange.state(.selecting, nil)
        let isPaired = await eventually { self.pair.isLive && self.pair.paired }
        XCTAssertTrue(isPaired)
        await old.letGo()
        let isLeft = await eventually {
            self.exchange.heard.filter { $0.line == 0 }.suffix(2).map(\.type) == ["LEAVE", "CLOSED"]
        }
        XCTAssertTrue(isLeft)
        await settle()
        XCTAssertTrue(pair.isLive)
        XCTAssertEqual(pair.status, .paired)
        XCTAssertNotNil(bench.savedSeat)
        XCTAssertEqual(exchange.heard.filter { $0.line == 1 && $0.type == "CLOSED" }.count, 0)
        XCTAssertNil(model.notice)
    }

    func testLeavingGivesUpAfterFiveMinutes() async throws {
        try await bench.startReading(as: .follower)
        exchange.isDown = true
        await bench.cut()
        await bench.pass(100)
        pair.leave()
        XCTAssertEqual(pair.status, .ended(reason: "left"))
        let before = exchange.lines.count
        await bench.pass(190)
        let near = exchange.lines.count
        XCTAssertGreaterThan(near, before + 10)
        await bench.pass(9)
        XCTAssertGreaterThan(exchange.lines.count, near, "until the 300th second")
        await bench.pass(1)
        let last = exchange.lines.count
        await bench.pass(300)
        XCTAssertEqual(exchange.lines.count, last)
    }

    func testTheOthersLostSeatEndsThePair() async throws {
        // The leader is gone: the server ends the pair for the follower.
        try await bench.startReading(as: .follower)
        await exchange.say(["type": "END", "reason": "resume_expired"])
        let isOver = await eventually { self.pair.status == .ended(reason: "resume_expired") }
        XCTAssertTrue(isOver)
        XCTAssertNil(bench.savedSeat)
        let lines = exchange.lines.count
        await bench.pass(30)
        XCTAssertEqual(exchange.lines.count, lines)

        // The follower is gone: the leader waits for another.
        await startOver()
        try await bench.startReading(as: .leader)
        XCTAssertTrue(model.showsPairedReader)
        await exchange.state(.waiting, follower: nil)
        await exchange.say(["type": "INVITE", "sessionId": "s1", "invite": [
            "inviteEpoch": 2, "inviteVersion": 2, "state": "open", "expiresInSec": 300,
            "code": "654321", "guestToken": "g2"] as [String: Any]])
        let isWaiting = await eventually { self.pair.code == "654321" }
        XCTAssertTrue(isWaiting)
        XCTAssertEqual(pair.status, .waiting)
        XCTAssertNotNil(bench.savedSeat)
        XCTAssertFalse(model.showsPairedReader)
        XCTAssertTrue(model.pairSheetItems.contains(.code))
    }
}
