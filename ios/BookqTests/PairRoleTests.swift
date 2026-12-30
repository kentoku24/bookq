import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// What each of the two may do to the shared book, and when a reader that
/// was closed by hand opens again.
@MainActor
final class PairRoleTests: XCTestCase {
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

    func testTheFollowerReadsAlone() async throws {
        try await bench.startReading(as: .follower)
        model.openWork("Other")
        XCTAssertEqual(model.openReader, .solo(path: "Other", fromStart: false))
        await settle()
        XCTAssertEqual(exchange.opened, [])
        XCTAssertTrue(pair.paired)
        XCTAssertEqual(pair.projection?.chapterFolder, "作品A/第1話")
    }

    /// A file that cannot be opened is refused before anyone hears of it.
    func testADamagedVolumeIsNeverShared() async throws {
        let host = "damaged-\(UUID().uuidString).test"
        StubLibrary.shelf(["S/v1.zip", "S/v2.zip"], broken: ["S/v2.zip"]).serve()
        let library = LibraryStore(api: StubURLProtocol.api(host: host))
        defer { LibraryStore.removeSnapshot(host: host) }
        await library.loadAndCheck()
        PairBench.stubHTTP()
        model.library = library

        try await bench.startReading(as: .leader)
        model.openWork("S/v2.zip")
        XCTAssertEqual(model.notice, "ファイルが壊れていて開けません")
        await settle()
        XCTAssertEqual(exchange.opened, [])
        XCTAssertNil(model.openReader)

        // That this device has all of it does not help the other one.
        library.offline = OfflineStore(apiProvider: { nil }, root: FileManager.default
            .temporaryDirectory.appendingPathComponent(host, isDirectory: true))
        library.offline?.testPut(.init(
            folder: "S/v2.zip", pageCount: 2, cachedCount: 2, bytes: 2, thumb: "p0.jpg",
            names: StubLibrary.names(2), addedAt: 1, lastReadAt: 1))
        XCTAssertFalse(library.isBroken("S/v2.zip"))
        let refusedAt = model.noticeAt
        model.openWork("S/v2.zip")
        XCTAssertGreaterThan(model.noticeAt, refusedAt)
        XCTAssertEqual(model.notice, "ファイルが壊れていて開けません")
        await settle()
        XCTAssertEqual(exchange.opened, [])
        XCTAssertNil(model.openReader)

        model.openWork("S/v1.zip")
        let isShared = await eventually { self.exchange.opened == ["S/v1.zip"] }
        XCTAssertTrue(isShared)
    }

    /// Going on where another device reads is for the solo reader: the
    /// shared one neither offers it nor goes there.
    func testAnotherDevicesPositionLeavesThePairAlone() async throws {
        for role in [PairRole.leader, .follower] {
            bench.tearDown()
            PairBench.stubHTTP()
            bench = await PairBench.open()
            try await bench.startReading(as: role)
            let screen = model.pairScreen
            model.progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 5000)
            XCTAssertFalse(model.openBook(ReaderHop(path: "Other")))
            await settle()
            XCTAssertNil(model.openReader)
            XCTAssertEqual(model.pairScreen, screen)
            XCTAssertTrue(model.showsPairedReader)
            XCTAssertEqual(exchange.opened, [])
        }
    }

    func testTheLeaderClosesAndComesBack() async throws {
        try await bench.startReading(as: .leader)
        model.suppressPairedReader()
        XCTAssertFalse(model.showsPairedReader)
        let isClosed = await eventually { self.exchange.activities == ["selecting"] }
        XCTAssertTrue(isClosed)
        await exchange.state(.selecting)
        let isSelecting = await eventually { self.pair.phase == .selecting }
        XCTAssertTrue(isSelecting)
        XCTAssertEqual(model.pairBannerText, "ペア中: 次の作品を選ぶか、ここから戻る")
        XCTAssertFalse(model.showsPairedReader)

        // Away and back while choosing.
        model.appPhaseChanged(.background)
        model.appPhaseChanged(.active)
        let isSaidAgain = await eventually { self.exchange.activities.count == 4 }
        XCTAssertTrue(isSaidAgain)
        XCTAssertEqual(Array(exchange.activities.dropFirst()),
                       ["suspended", "active", "selecting"])
        await exchange.state(.reading)
        await exchange.state(.selecting)
        await settle()
        XCTAssertEqual(model.pairBannerText, "ペア中: 次の作品を選ぶか、ここから戻る")

        // The row leads back.
        model.reenterPairedReader()
        let isAsked = await eventually { self.exchange.activities.count == 5 }
        XCTAssertTrue(isAsked)
        await settle()
        XCTAssertEqual(exchange.activities.count, 5)
        XCTAssertEqual(exchange.activities.last, "active")
        await exchange.state(.reading)
        let isBack = await eventually { self.model.showsPairedReader && self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertEqual(pair.projection?.ref?.name, "p1.png")
        XCTAssertEqual(pair.projection?.spreadIndex, 0)
        XCTAssertEqual(exchange.opened, [])

        // Closed again, and then hidden.
        model.suppressPairedReader()
        let isSaidOnceMore = await eventually { self.exchange.activities.count == 6 }
        XCTAssertTrue(isSaidOnceMore)
        await exchange.state(.selecting)
        let isAway = await eventually { self.pair.phase == .selecting }
        XCTAssertTrue(isAway)
        model.visibility.testApply(owner: "a@x.jp", revision: 5, roots: ["作品A"])
        XCTAssertEqual(model.pairBannerText, "ペア中: 作品を選んでください")
        let before = exchange.activities.count
        model.reenterPairedReader()
        await settle()
        XCTAssertEqual(exchange.activities.count, before)
        XCTAssertFalse(model.showsPairedReader)
    }

    /// The answer to the closing arrives after the leader came back. It must
    /// not leave them choosing the next time the app comes to the front.
    func testALateAnswerDoesNotReopenTheChoice() async throws {
        try await bench.startReading(as: .leader)
        await exchange.lines.last?.leaveActivityToTheTest()
        model.suppressPairedReader()
        model.reenterPairedReader()
        let isSaid = await eventually { self.exchange.activities == ["selecting", "active"] }
        XCTAssertTrue(isSaid)
        await exchange.accept(try await exchange.next("SET_ACTIVITY"))
        await exchange.state(.selecting)
        let isLate = await eventually { self.pair.phase == .selecting }
        XCTAssertTrue(isLate)
        XCTAssertFalse(pair.isBrowsing)
        await exchange.accept(try await exchange.next("SET_ACTIVITY"))
        await exchange.state(.reading)
        let isReading = await eventually { self.pair.phase == .reading }
        XCTAssertTrue(isReading)
        XCTAssertFalse(pair.isBrowsing)
        XCTAssertTrue(model.showsPairedReader)

        model.appPhaseChanged(.background)
        model.appPhaseChanged(.active)
        for _ in 0..<2 { await exchange.accept(try await exchange.next("SET_ACTIVITY")) }
        await assertSaid(["selecting", "active", "suspended", "active"])
        XCTAssertTrue(model.showsPairedReader)
    }

    // MARK: The next work

    private static let next = PairExchange.Book(folder: "作品B/第1話", epoch: 2)

    private func startOver() async {
        bench.tearDown()
        PairBench.stubHTTP()
        bench = await PairBench.open()
    }

    /// The leader closes the shared book to look for another one.
    private func lookForTheNext(file: StaticString = #filePath,
                                line: UInt = #line) async throws {
        try await bench.startReading(as: .leader)
        model.suppressPairedReader()
        let isSaid = await eventually { self.exchange.activities == ["selecting"] }
        XCTAssertTrue(isSaid, file: file, line: line)
        await exchange.state(.selecting)
        let isSelecting = await eventually { self.pair.phase == .selecting }
        XCTAssertTrue(isSelecting, file: file, line: line)
    }

    /// The leader picks another book. The server has not opened it yet.
    private func pickTheNext(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await lookForTheNext(file: file, line: line)
        model.openWork(Self.next.folder)
        await exchange.accept(try await exchange.next("OPEN_WORK", file: file, line: line))
    }

    /// Everything said of being here, away or choosing, once it is as many.
    private func assertSaid(_ states: [String], _ what: String = "",
                            file: StaticString = #filePath, line: UInt = #line) async {
        _ = await eventually { self.exchange.activities.count >= states.count }
        await settle()
        XCTAssertEqual(exchange.activities, states, what, file: file, line: line)
    }

    private func assertTheNextIsOpen(_ what: String, file: StaticString = #filePath,
                                     line: UInt = #line) async {
        let isOpen = {
            self.model.showsPairedReader && self.pair.projection?.ref
                == PairPageRef(folder: Self.next.folder, name: "p1.png")
        }
        _ = await eventually(isOpen)
        await settle()
        XCTAssertTrue(isOpen(), what, file: file, line: line)
        XCTAssertFalse(pair.isBrowsing, what, file: file, line: line)
        XCTAssertEqual(exchange.activities.filter { $0 == "selecting" }.count, 1, what,
                       file: file, line: line)
    }

    private func leaveAndComeBack() async {
        let said = exchange.activities.count
        model.appPhaseChanged(.background)
        model.appPhaseChanged(.active)
        let isSaid = await eventually { self.exchange.activities.count >= said + 2 }
        XCTAssertTrue(isSaid)
    }

    private enum Meanwhile: CaseIterable { case follower, leader, line }

    /// The work was opened while somebody was away. However the leader comes
    /// back after that, "selecting" would take both out of it again.
    func testAWorkOpenedWhileSomebodyIsAwayStaysOpen() async throws {
        for away in Meanwhile.allCases {
            for lineBreaks in [false, true] {
                let what = "\(away) away, then the \(lineBreaks ? "line" : "app")"
                await startOver()
                try await pickTheNext()
                switch away {
                case .follower:
                    await exchange.state(.paused, follower: "suspended")
                    let isPaused = await eventually { self.pair.phase == .paused }
                    XCTAssertTrue(isPaused, what)
                    XCTAssertTrue(pair.isBrowsing, "\(what): nothing is open yet")
                    await exchange.table(Self.next)
                    await exchange.state(.paused, Self.next, follower: "suspended")
                case .leader:
                    model.appPhaseChanged(.background)
                    await exchange.table(Self.next)
                    await exchange.state(.paused, Self.next, leader: "suspended")
                    let isHeard = await eventually { self.pair.lastState?.workEpoch == 2 }
                    XCTAssertTrue(isHeard, what)
                    model.appPhaseChanged(.active)
                case .line:
                    await bench.cut()
                    await bench.pass(1)
                    try await bench.acceptResume(.reading, Self.next)
                }
                await assertTheNextIsOpen(what)

                if lineBreaks {
                    await bench.cut()
                    await bench.pass(1)
                    try await bench.acceptResume(.paused, Self.next)
                    let isBack = await eventually { self.pair.isLive }
                    XCTAssertTrue(isBack, what)
                } else {
                    await leaveAndComeBack()
                }
                await assertTheNextIsOpen("\(what), afterwards")
            }
        }
    }

    /// The process was stopped when the server opened the work: that is
    /// heard only after the app is back in front.
    func testAWorkOpenedWhileTheAppWasStoppedStaysOpen() async throws {
        try await pickTheNext()
        await exchange.lines.last?.leaveActivityToTheTest()
        model.appPhaseChanged(.background)
        model.appPhaseChanged(.active)
        let isSaid = await eventually {
            self.exchange.activities == ["selecting", "suspended", "active"]
        }
        XCTAssertTrue(isSaid)
        await settle()
        await exchange.table(Self.next)
        await exchange.state(.paused, Self.next, leader: "suspended")
        for said in exchange.heard("SET_ACTIVITY").suffix(2) { await exchange.accept(said) }
        await exchange.state(.reading, Self.next)
        await assertTheNextIsOpen("stopped")
    }

    /// The work could not be opened, so the leader is still looking for one.
    func testAWorkThatDoesNotOpenKeepsTheChoice() async throws {
        try await pickTheNext()
        await exchange.say(["type": "ERROR", "sessionId": "s1", "code": "not_found"])
        await exchange.state(.selecting)
        await settle()
        XCTAssertTrue(pair.isBrowsing)

        await leaveAndComeBack()
        await assertSaid(["selecting", "suspended", "active", "selecting"])

        // The server was not told of a line that broke: it still knows.
        for (phase, isRepeated) in [(PairPhase.selecting, false), (.paused, true)] {
            let said = exchange.activities
            await bench.cut()
            await bench.pass(1)
            await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(.leader))
            await settle()
            XCTAssertEqual(exchange.activities, said, "\(phase): too early to tell")
            await exchange.state(phase)
            let isBack = await eventually { self.pair.isLive }
            XCTAssertTrue(isBack, "\(phase)")
            await assertSaid(said + (isRepeated ? ["selecting"] : []), "\(phase)")
            XCTAssertTrue(pair.isBrowsing, "\(phase)")
        }
    }

    private enum Outcome: CaseIterable { case opened, failed, refused, cut, lost }

    /// The leader comes back and picks a work before the server has answered.
    /// "selecting" would overtake the work: it waits until that is settled,
    /// and is said only if nothing opened.
    func testAWorkPickedRightAfterComingBackStaysOpen() async throws {
        for outcome in Outcome.allCases {
            let what = "\(outcome)"
            var asked = ["selecting", "suspended", "active"]
            await startOver()
            try await lookForTheNext()
            _ = try await exchange.next("SET_ACTIVITY")
            await exchange.lines.last?.leaveActivityToTheTest()
            await leaveAndComeBack()
            model.openWork(Self.next.folder)
            let pick = try await exchange.next("OPEN_WORK")
            for _ in 0..<2 { await exchange.accept(try await exchange.next("SET_ACTIVITY")) }
            await exchange.state(.reading)
            await assertSaid(asked, "\(what): on its way")

            if outcome == .refused {
                await exchange.refuse(pick, "no_initial_page")
            } else if outcome != .lost {
                await exchange.accept(pick)
                await exchange.state(.loading)
                await assertSaid(asked, "\(what): loading")

                // Away once more, which hides the loading for a while.
                await leaveAndComeBack()
                await exchange.accept(try await exchange.next("SET_ACTIVITY"))
                await exchange.state(.paused, leader: "suspended")
                await exchange.accept(try await exchange.next("SET_ACTIVITY"))
                await exchange.state(.loading)
                asked += ["suspended", "active"]
                await assertSaid(asked, "\(what): still loading")
            }
            switch outcome {
            case .opened:
                await exchange.table(Self.next)
                await exchange.state(.reading, Self.next)
                await assertTheNextIsOpen(what)
                continue
            case .failed:
                await exchange.say(["type": "ERROR", "sessionId": "s1", "code": "not_found"])
            case .cut, .lost:
                await bench.cut()
                await bench.pass(1)
                try await bench.acceptResume(.loading)
                await assertSaid(asked, "\(what): may still be loading")
                await exchange.state(.reading)
            case .refused:
                break
            }
            await assertSaid(asked + ["selecting"], what)
            XCTAssertTrue(pair.isBrowsing, what)
            XCTAssertFalse(model.showsPairedReader, what)
        }
    }

    /// For the server a shift by one page is a new table, too, and ends the
    /// browsing. The leader is still looking for a work.
    func testAShiftDoesNotEndTheChoice() async throws {
        let shifted = PairExchange.Book(epoch: 2, offset: 1)
        for phase in [PairPhase.loading, .paused] {
            for (isCut, book) in [(true, shifted), (true, .init()), (false, shifted)] {
                let what = "\(phase), cut \(isCut), epoch \(book.epoch)"
                await startOver()
                try await bench.startReading(as: .leader)
                if isCut { await bench.cut() }
                model.suppressPairedReader()
                await assertSaid(isCut ? [] : ["selecting"], what)
                if isCut {
                    await bench.pass(1)
                    try await bench.acceptResume(phase, book)
                } else {
                    await exchange.table(book)
                    await exchange.state(phase, book)
                }
                await assertSaid(isCut ? ["selecting"] : ["selecting", "selecting"], what)
                XCTAssertTrue(pair.isBrowsing, what)
                XCTAssertFalse(model.showsPairedReader, what)
            }
        }
    }

    /// The app was started again while the leader was choosing: only the
    /// server knows of it. From then on it is a choice like any other.
    func testAChoiceTakenUpAfterARelaunchGoesOn() async throws {
        for phase in [PairPhase.loading, .paused] {
            await startOver()
            try await lookForTheNext()
            await bench.relaunch(afterACrash: true)
            try await bench.acceptResume(.selecting)
            let isTakenUp = await eventually { self.pair.isBrowsing }
            XCTAssertTrue(isTakenUp, "\(phase)")
            XCTAssertEqual(model.pairBannerText, "ペア中: 次の作品を選ぶか、ここから戻る")

            await bench.cut()
            await bench.pass(1)
            try await bench.acceptResume(phase)
            await assertSaid(["selecting", "selecting"], "\(phase)")
            XCTAssertTrue(pair.isBrowsing, "\(phase)")
            XCTAssertFalse(model.showsPairedReader, "\(phase)")

            // The row leads back all the same.
            await exchange.state(.selecting)
            let isSelecting = await eventually { self.pair.phase == .selecting }
            XCTAssertTrue(isSelecting, "\(phase)")
            model.reenterPairedReader()
            await assertSaid(["selecting", "selecting", "active"], "\(phase)")
            await exchange.state(.reading)
            let isBack = await eventually { self.model.showsPairedReader }
            XCTAssertTrue(isBack, "\(phase)")
        }
    }

    // MARK: -

    func testAClosedReaderIgnoresAShift() async throws {
        try await bench.startReading(as: .follower)
        model.suppressPairedReader()
        XCTAssertFalse(model.showsPairedReader)

        await bench.share(.init(epoch: 2, offset: 1))
        let isShifted = await eventually { self.pair.lastState?.workEpoch == 2 }
        XCTAssertTrue(isShifted)
        XCTAssertFalse(model.showsPairedReader)

        await bench.share(.init(folder: "作品B/第1話", epoch: 3, offset: 1))
        let isOpen = await eventually { self.model.showsPairedReader }
        XCTAssertTrue(isOpen)
    }
}
