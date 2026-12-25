import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// Works hidden on this device: their names stay off the wire, and a shared
/// one shows a sentence instead of its page.
@MainActor
final class PairHiddenWorkTests: XCTestCase {
    private var bench: PairBench!
    private var exchange: PairExchange { bench.exchange }
    private var pair: PairStore { bench.pair }
    private var model: AppModel { bench.model }

    private static let secret = PairExchange.Book(folder: "Secret/1")

    override func setUp() async throws {
        StubURLProtocol.reset()
    }

    override func tearDown() async throws {
        bench?.tearDown()
        bench = nil
    }

    /// The server says that `hidden` is hidden (nil: 500); the app has heard
    /// so already, or not yet.
    private func start(hidden: [String]?, isKnown: Bool = true, page: Int = 200) async {
        bench?.tearDown()
        PairBench.stubHTTP(hidden: hidden, page: page)
        bench = await PairBench.open(knowsHidden: isKnown)
        XCTAssertEqual(model.visibility.guardPath("Secret/1"),
                       !isKnown ? .pending : hidden == ["Secret"] ? .hidden : .allow)
    }

    private func assertNothingSaid(_ name: String, file: StaticString = #filePath,
                                   line: UInt = #line) {
        XCTAssertEqual(exchange.heard.filter { $0.text.contains(name) }.map(\.type), [],
                       file: file, line: line)
    }

    // MARK: On the wire

    func testHiddenWorksNeverReachTheWire() async throws {
        await start(hidden: ["Secret"])
        model.progress.record(path: "Secret/1", page: 1, total: 4)
        XCTAssertEqual(model.progress.lastRead?.path, "Secret/1")
        try await bench.enterPair(as: .leader)
        await exchange.state(.selecting, nil)
        let isPaired = await eventually { self.pair.paired }
        XCTAssertTrue(isPaired)
        await settle()
        model.openWork("Secret/1")
        await settle()
        XCTAssertEqual(exchange.opened, [])
        assertNothingSaid("Secret")
        XCTAssertNil(model.openReader)

        model.openWork("Other")
        let isSent = await eventually { self.exchange.opened == ["Other"] }
        XCTAssertTrue(isSent)

        model.visibility.showAll = true
        model.openWork("Secret/1")
        let isShared = await eventually { self.exchange.opened.count > 1 }
        XCTAssertTrue(isShared)
        await settle()
        XCTAssertEqual(exchange.opened, ["Other", "Secret/1"])
    }

    func testAnUnknownVerdictIsAskedFirst() async throws {
        for isByHand in [true, false] {
            for served in [["Secret"], nil, []] as [[String]?] {
                let what = "by hand \(isByHand), served \(String(describing: served))"
                await start(hidden: served, isKnown: false)
                if !isByHand { model.progress.record(path: "Secret/1", page: 0, total: 4) }
                try await bench.enterPair(as: .leader)
                await exchange.state(.selecting, nil)
                let isPaired = await eventually { self.pair.paired }
                XCTAssertTrue(isPaired, what)
                if isByHand { model.openWork("Secret/1") }
                let isAsked = await eventually {
                    StubURLProtocol.hits(path: "api/v1/folder-visibility") > 0
                }
                XCTAssertTrue(isAsked, what)
                if served == [] {
                    let isSent = await eventually { !self.exchange.opened.isEmpty }
                    XCTAssertTrue(isSent, what)
                }
                await settle()
                XCTAssertEqual(exchange.opened, served == [] ? ["Secret/1"] : [], what)
                if served != [] { assertNothingSaid("Secret") }
            }
        }
    }

    // MARK: On the screen

    private let barred = "この端末では開けない作品です"
    private let barredRow = "ペア中: この端末では開けない作品です"

    /// The follower, with `Secret/1` shared by the other device and the
    /// paired reader on screen.
    private func shareSecret() async throws {
        bench.show()
        try await bench.enterPair(as: .follower)
        await bench.share(Self.secret)
        let isShared = await eventually { self.pair.projection != nil }
        XCTAssertTrue(isShared)
    }

    private func assertNoName(file: StaticString = #filePath, line: UInt = #line) {
        let words = model.pairScreen.texts + [model.pairBannerText ?? ""]
        for word in words {
            XCTAssertFalse(word.contains("Secret"), word, file: file, line: line)
            XCTAssertFalse(word.contains("1/"), word, file: file, line: line)
        }
    }

    func testAHiddenSharedBookShowsNothing() async throws {
        await start(hidden: ["Secret"])
        try await shareSecret()
        XCTAssertEqual(model.pairScreen.texts, [barred])
        XCTAssertEqual(model.pairScreen.controls, [.close])
        XCTAssertEqual(model.pairBannerText, barredRow)
        assertNoName()

        bench.tryEveryMove()
        await settle(0.5)
        XCTAssertEqual(bench.moves, [])
        XCTAssertEqual(PairBench.pageImageRequests, 0)
        XCTAssertFalse(bench.pageIsVisible)
        XCTAssertEqual(exchange.heard("READY").count, 1)
    }

    func testAMissingPageLooksTheSame() async throws {
        await start(hidden: [], page: 404)
        try await shareSecret()
        let isMissed = await eventually { self.model.pairScreen.texts == [self.barred] }
        XCTAssertTrue(isMissed)
        XCTAssertEqual(model.pairBannerText, barredRow)
        assertNoName()
        bench.tryEveryMove()
        await settle()
        XCTAssertEqual(bench.moves, [])

        for lineIsDown in [false, true] {
            await start(hidden: [], page: 500)
            if lineIsDown { StubURLProtocol.failWith = .networkConnectionLost }
            try await shareSecret()
            let isAsked = await eventually { PairBench.pageImageRequests > 0 }
            XCTAssertTrue(isAsked)
            await settle(0.5)
            XCTAssertEqual(model.pairScreen.texts, [], "network \(lineIsDown)")
            XCTAssertEqual(model.pairBannerText, "同期中: 1/2", "network \(lineIsDown)")
        }
    }

    func testAMissingPageIsAskedForAgainAfterTheBlack() async throws {
        await start(hidden: [], page: 404)
        try await shareSecret()
        let isMissed = await eventually { self.model.pairScreen.texts == [self.barred] }
        XCTAssertTrue(isMissed)
        let asked = PairBench.pageImageRequests

        await exchange.state(.paused, Self.secret, side: bench.side, leader: "offline")
        let isDark = await eventually { self.pair.isBlackedOut }
        XCTAssertTrue(isDark)
        await settle()
        XCTAssertEqual(model.pairScreen.texts, [])
        XCTAssertEqual(PairBench.pageImageRequests, asked)

        PairBench.stubHTTP(page: 200)
        await exchange.state(.reading, Self.secret, side: bench.side)
        let isVisible = await eventually { self.bench.pageIsVisible }
        XCTAssertTrue(isVisible)
        XCTAssertEqual(model.pairScreen.texts, [])
    }

    func testShowAllOpensAndClosesTheBook() async throws {
        await start(hidden: ["Secret"])
        try await shareSecret()
        XCTAssertEqual(model.pairScreen.texts, [barred])
        XCTAssertEqual(PairBench.pageImageRequests, 0)

        model.visibility.showAll = true
        let isVisible = await eventually { self.bench.pageIsVisible }
        XCTAssertTrue(isVisible)
        await settle()
        XCTAssertEqual(PairBench.pageImageRequests, 1)
        XCTAssertEqual(model.pairScreen.texts, [])
        XCTAssertEqual(model.pairBannerText, "同期中: 1/2")

        model.visibility.showAll = false
        let isGone = await eventually { !self.bench.pageIsVisible }
        XCTAssertTrue(isGone)
        XCTAssertEqual(model.pairScreen.texts, [barred])
        XCTAssertEqual(model.pairBannerText, barredRow)
        XCTAssertEqual(PairBench.pageImageRequests, 1)
    }

    func testAnUnknownSharedBookIsNotShownYet() async throws {
        for isHidden in [true, false] {
            await start(hidden: nil, isKnown: false)
            let gate = AsyncGate(), png = PairBench.pagePNG
            StubURLProtocol.asyncHandler = { request in
                if request.url?.path == "/api/v1/folder-visibility" { await gate.wait() }
                return PairBench.answer(request, hidden: isHidden ? ["Secret"] : [],
                                        page: 200, png: png)
            }
            try await shareSecret()
            let isAsked = await eventually {
                StubURLProtocol.hits(path: "api/v1/folder-visibility") > 0
            }
            XCTAssertTrue(isAsked)
            XCTAssertEqual(model.pairScreen.texts, ["読込中…"])
            XCTAssertEqual(model.pairScreen.controls, [.close])
            XCTAssertEqual(model.pairBannerText, "ペア中: 読み込み中…")
            assertNoName()
            bench.tryEveryMove()
            await settle()
            XCTAssertEqual(bench.moves, [])
            XCTAssertEqual(PairBench.pageImageRequests, 0)
            XCTAssertEqual(exchange.heard("READY").count, 1)

            gate.resume()
            if isHidden {
                let isBarred = await eventually {
                    self.model.pairScreen.texts == [self.barred]
                }
                XCTAssertTrue(isBarred)
                await settle()
                XCTAssertEqual(PairBench.pageImageRequests, 0)
            } else {
                let isVisible = await eventually { self.bench.pageIsVisible }
                XCTAssertTrue(isVisible)
                await settle()
                XCTAssertEqual(PairBench.pageImageRequests, 1)
                XCTAssertEqual(model.pairScreen.texts, [])
            }
        }
    }
}
