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

    /// The window shows a sentence with its button in the middle, and
    /// neither the page count nor the slider of the book.
    private func assertNoChrome(file: StaticString = #filePath, line: UInt = #line) async {
        // Had it been there, it would have come up by now.
        await settle()
        XCTAssertFalse(bench.has(UISlider.self), "the slider", file: file, line: line)
        XCTAssertFalse(bench.has(UIScrollView.self), "the page", file: file, line: line)
        XCTAssertFalse(bench.chromeIsVisible, "the page count", file: file, line: line)
    }

    func testAHiddenSharedBookShowsNothing() async throws {
        await start(hidden: ["Secret"])
        try await shareSecret()
        await assertNoChrome()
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
        await assertNoChrome()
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

    /// The page is missing, not the book: the next one is shown, and whoever
    /// comes back finds the page once its file is there.
    func testAMissingPageIsAskedForAgainOnTheWayBack() async throws {
        await start(hidden: [])
        let answer = StubURLProtocol.handler!
        StubURLProtocol.handler = { request in
            let isMissing = PairBench.isPageImage(request.url?.path ?? "")
                && request.url?.lastPathComponent == "p1.png"
            return isMissing ? .init(status: 404, body: Data()) : answer(request)
        }
        try await shareSecret()
        let isMissed = await eventually { self.model.pairScreen.texts == [self.barred] }
        XCTAssertTrue(isMissed)

        await exchange.state(.reading, Self.secret, spread: "s1", side: bench.side)
        let isNextVisible = await eventually { self.bench.pageIsVisible }
        XCTAssertTrue(isNextVisible)
        XCTAssertEqual(model.pairScreen.texts, [])

        StubURLProtocol.handler = answer
        await exchange.state(.reading, Self.secret, side: bench.side)
        let isBack = await eventually {
            self.pair.projection?.ref?.name == "p1.png" && self.bench.pageIsVisible
        }
        XCTAssertTrue(isBack)
        await settle()
        XCTAssertEqual(model.pairScreen.texts, [])
        XCTAssertTrue(bench.pageIsVisible)
    }

    func testAMissingPageIsAskedForAgainAfterTheBlack() async throws {
        await start(hidden: [], page: 404)
        try await shareSecret()
        let isMissed = await eventually { self.model.pairScreen.texts == [self.barred] }
        XCTAssertTrue(isMissed)
        // The page may ask once more on its way off the screen.
        await settle()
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
        XCTAssertTrue(bench.has(UISlider.self))
        XCTAssertTrue(bench.chromeIsVisible)
        XCTAssertEqual(PairBench.pageImageRequests, 1)
        XCTAssertEqual(model.pairScreen.texts, [])
        XCTAssertEqual(model.pairBannerText, "同期中: 1/2")

        model.visibility.showAll = false
        let isGone = await eventually { !self.bench.pageIsVisible }
        XCTAssertTrue(isGone)
        await assertNoChrome()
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
            await assertNoChrome()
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

    /// An alert has a window of its own, over the black: a question goes, and
    /// what could not be done is said once there is light.
    func testNoAlertLiesOverTheBlack() async throws {
        await start(hidden: [])
        let gate = AsyncGate(), png = PairBench.pagePNG
        StubURLProtocol.asyncHandler = { request in
            guard request.httpMethod == "PUT" else {
                return PairBench.answer(request, hidden: [], page: 200, png: png)
            }
            await gate.wait()
            return .init(status: 500, body: Data())
        }
        let prompt = model.visibilityPrompt
        model.visibility.showAll = true
        try await bench.startReading(as: .follower)
        func goes(_ status: String) async {
            await exchange.state(status == "active" ? .reading : .paused, side: bench.side,
                                 leader: status)
            let isSeen = await eventually { self.pair.isBlackedOut == (status != "active") }
            XCTAssertTrue(isSeen)
            await settle()
        }

        // A question on screen, and one that is still being put together.
        prompt.ask("作品B", hides: true)
        let isAsked = await eventually { prompt.shown?.change != nil }
        XCTAssertTrue(isAsked)
        await goes("suspended")
        XCTAssertNil(prompt.shown)
        await goes("active")
        XCTAssertNil(prompt.shown, "the question was taken back")
        prompt.ask("作品B", hides: true)
        await goes("suspended")
        await goes("active")
        XCTAssertNil(prompt.shown)

        // A refusal that arrives in the black.
        prompt.confirm(.init(path: "作品B", hides: true))
        let isSent = await eventually {
            StubURLProtocol.requests.contains { $0.request.httpMethod == "PUT" }
        }
        XCTAssertTrue(isSent)
        await goes("suspended")
        gate.resume()
        let isAnswered = await eventually { !self.model.visibility.saving }
        XCTAssertTrue(isAnswered)
        await settle()
        XCTAssertNil(prompt.shown)
        await goes("active")
        let refusal = try XCTUnwrap(prompt.shown)
        XCTAssertEqual(refusal.title, "隠せませんでした")

        // One that was there already comes back.
        await goes("suspended")
        XCTAssertNil(prompt.shown)
        await goes("active")
        XCTAssertEqual(prompt.shown, refusal)
        prompt.close(refusal)
        XCTAssertNil(prompt.shown)
    }

    /// Without an answer the question is put again every 3 s.
    func testAnUnansweredVerdictIsAskedForAgain() async throws {
        for hidden in [["Secret"], []] {
            await start(hidden: nil, isKnown: false)
            try await shareSecret()
            func asked() -> Int { StubURLProtocol.hits(path: "api/v1/folder-visibility") }
            var before = 0
            for round in 1...2 {
                let isAsked = await eventually { asked() > before }
                XCTAssertTrue(isAsked, "round \(round)")
                await settle()
                before = asked()
                XCTAssertEqual(before, round)
                XCTAssertEqual(model.pairScreen.texts, ["読込中…"], "round \(round)")
                await bench.pass(2.5)
                XCTAssertEqual(asked(), before, "round \(round)")
                if round == 2 { PairBench.stubHTTP(hidden: hidden) }
                await bench.pass(0.5)
            }
            if hidden.isEmpty {
                let isVisible = await eventually { self.bench.pageIsVisible }
                XCTAssertTrue(isVisible)
                XCTAssertEqual(model.pairScreen.texts, [])
            } else {
                let isBarred = await eventually {
                    self.model.pairScreen.texts == [self.barred]
                }
                XCTAssertTrue(isBarred)
                XCTAssertEqual(PairBench.pageImageRequests, 0)
            }
            await settle()
            before = asked()
            await bench.pass(10)
            await settle()
            XCTAssertEqual(asked(), before, "it is known now")
        }
    }
}
