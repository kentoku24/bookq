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
        model.suppressPairedReader()
        model.reenterPairedReader()
        let isSaid = await eventually { self.exchange.activities == ["selecting", "active"] }
        XCTAssertTrue(isSaid)
        await exchange.state(.selecting)
        let isLate = await eventually { self.pair.phase == .selecting }
        XCTAssertTrue(isLate)
        await exchange.state(.reading)
        let isReading = await eventually { self.pair.phase == .reading }
        XCTAssertTrue(isReading)
        XCTAssertFalse(pair.isBrowsing)
        XCTAssertTrue(model.showsPairedReader)

        model.appPhaseChanged(.background)
        model.appPhaseChanged(.active)
        let isBack = await eventually { self.exchange.activities.count == 4 }
        XCTAssertTrue(isBack)
        await settle()
        XCTAssertEqual(Array(exchange.activities.dropFirst(2)), ["suspended", "active"])
        XCTAssertTrue(model.showsPairedReader)
    }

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
