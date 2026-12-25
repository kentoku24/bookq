import BookqCore
import Foundation
import Testing
import UIKit
@testable import Bookq

/// The book that two devices share, as it stands on the screen of one.
@MainActor
@Suite struct PairScreensTests {
    private let host = Host(), server: Parrot, exchange = Exchange(), account: Account
    /// One volume with two parts, three pages each.
    private let volume = LibraryPath("潮風/1.zip"), night = LibraryPath("夜汽車/1.zip")
    private var parts: [LibraryPath] { [volume.child("一話"), volume.child("二話")] }

    init() throws {
        server = try Parrot { [host] in await host.answer($0) }
        account = Account(credentials: Credentials(server: server.url)) { [exchange] in exchange.open() }
    }

    private func bring() async {
        let a = Book(path: volume, work: "潮風", label: "第1巻", parts: parts.map { Part(path: $0, title: $0.raw.split(separator: "/").last.map(String.init)!, pages: 3) },
                     pages: (0..<6).map { Page(name: "p\($0 % 3 + 1).png", version: "v", width: 800, height: 1200) })
        let b = Book(path: night, work: "夜汽車", label: "第1巻", parts: [Part(path: night, title: "", pages: 3)],
                     pages: (1...3).map { Page(name: "p\($0).png", version: "v", width: 800, height: 1200) })
        host.set([a, b].map { b in
            Work(id: b.work, title: b.work, roots: [b.path.root],
                 books: [BookSummary(path: b.path, label: b.label, pages: b.pages.count, cover: b.path.child("1.jpg"), parts: b.parts)])
        }, [a, b])
        exchange.table = Exchange.table(parts.map { ($0.raw, ["p1.png", "p2.png", "p3.png"]) })
        await account.library.refresh()
    }

    private var scene: UIWindowScene {
        get throws { try #require(UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first) }
    }

    /// On screen, in front of everything else.
    private func put(_ c: UIViewController) throws -> UIWindow {
        let w = UIWindow(windowScene: try scene)
        w.rootViewController = c
        w.isHidden = false
        w.layoutIfNeeded()
        return w
    }

    private func find<V: UIView>(_ type: V.Type, in v: UIView) -> [V] {
        v.subviews.flatMap { ($0 as? V).map { [$0] } ?? find(type, in: $0) }
    }

    private func part(_ id: String, in v: UIView) -> UIView? {
        v.accessibilityIdentifier == id ? v : v.subviews.lazy.compactMap { part(id, in: $0) }.first
    }

    /// Everything there is to read, on screen or for VoiceOver.
    private func words(_ v: UIView) -> [String] {
        guard !v.isHidden else { return [] }
        return [(v as? UILabel)?.text, v.accessibilityLabel].compactMap { $0 } + v.subviews.flatMap(words)
    }

    private func says(_ v: UIView, _ text: String) async -> Bool {
        await until(within: 5) { words(v).contains { $0.contains(text) } }
    }

    /// The page of the volume that is on screen.
    private func shown(_ r: UIViewController) -> Int? {
        find(FaceView.self, in: r.view).first { !$0.isHidden }?.leaf?.face.first
    }

    private final class Room: PairReaderHost {
        var closed = 0
        func pairReaderWantsToClose(_ reader: PairReaderController) { closed += 1 }
        func pairReaderWantsPairing() {}
        func readerPulled(_ y: CGFloat) {}
        func readerTouched() -> Bool { false }
    }

    private func reader(as role: PairRole) async throws -> PairReaderController {
        await bring()
        try await exchange.read(account.pair, as: role)
        return PairReaderController(account: account)
    }

    private func payload(_ type: String) async throws -> [String: Any] {
        try await exchange.next(type)["payload"] as? [String: Any] ?? [:]
    }

    // MARK: The page

    @Test(arguments: [(PairRole.leader, [0, 2, 3, 5]), (.follower, [1, nil, 4, nil])])
    func eachDeviceShowsItsOwnSide(_ role: PairRole, _ pages: [Int?]) async throws {
        let r = try await reader(as: role), w = try put(r)
        defer { w.isHidden = true; r.willClose(); account.close() }
        for (n, page) in pages.enumerated() {
            await exchange.say(Exchange.state(10 + n, "reading", spread: "s\(n)"))
            #expect(await until(within: 5) { shown(r) == page && words(r.view).contains("空白") == (page == nil) }, "\(n)")
        }
        // They change places.
        await exchange.say(Exchange.state(20, "reading", spread: "s0", side: .left))
        #expect(await until(within: 5) { shown(r) == (role == .leader ? 1 : 0) })
    }

    /// Nothing moves before the server has said so, for then it would move
    /// only here.
    @Test func turningIsAskedForAndNotDone() async throws {
        let r = try await reader(as: .follower), w = try put(r)
        defer { w.isHidden = true; r.willClose(); account.close() }
        #expect(await until(within: 5) { shown(r) == 1 })
        let page = try #require(part("pairPage", in: r.view))
        page.accessibilityIncrement()
        let turn = try await payload("TURN")
        #expect(turn["delta"] as? Int == 1 && turn["fromChapter"] as? String == parts[0].raw)
        #expect(shown(r) == 1)
        // There is nothing before the first page.
        page.accessibilityDecrement()
        #expect(await says(r.view, "最初のページです"))
        await exchange.say(Exchange.state(6, "reading", spread: "s3"))
        #expect(await says(r.view, "空白"))
        page.accessibilityIncrement()
        #expect(await says(r.view, "最後のページです"))
        page.accessibilityDecrement()
        #expect(try await payload("TURN")["delta"] as? Int == -1)
        #expect(await exchange.heard("TURN").count == 2)
    }

    @Test func thePanelMovesTheBookForBoth() async throws {
        let r = try await reader(as: .leader), w = try put(r)
        defer { w.isHidden = true; r.willClose(); account.close() }
        await exchange.say(Exchange.state(6, "reading", spread: "s2"))
        #expect(await until(within: 5) { shown(r) == 3 })
        let panel = try #require(find(PairControls.self, in: r.view).first)
        #expect(panel.isHidden)
        _ = part("pairPage", in: r.view)?.accessibilityActivate()
        #expect(!panel.isHidden)
        #expect(await says(panel, "潮風  二話"))
        #expect(words(panel).contains("3 / 4"))
        // The line covers the chapter, not the book.
        let line = try #require(find(Scrubber.self, in: panel).first)
        #expect(line.count == 2 && line.page == 0 && line.isEnabled)
        line.onDone?(1)
        #expect(try await payload("GOTO")["page"] as? [String: String] == ["folder": parts[1].raw, "name": "p3.png"])
        func press(_ name: String) throws {
            try #require(find(UIButton.self, in: panel).first { $0.accessibilityLabel == name }).sendActions(for: .primaryActionTriggered)
        }
        try press("左右を入れ替え")
        #expect(try await payload("SWAP_SIDES")["leaderSide"] as? String == "left")
        try press("ずらしを戻す")
        #expect(try await payload("SET_OFFSET")["offset"] as? Int == 0)
        // Nothing of this while the other one is away.
        await exchange.say(Exchange.state(7, "paused", spread: "s2"))
        #expect(await says(r.view, "相手が離席しています"))
        #expect(!line.isEnabled && shown(r) == 3)
        #expect(find(UIButton.self, in: panel).filter { !$0.isEnabled }.count == 2)
    }

    @Test func aBrokenLineLeavesThePageWhereItIs() async throws {
        let r = try await reader(as: .follower), w = try put(r)
        defer { w.isHidden = true; r.willClose(); account.close() }
        #expect(await until(within: 5) { shown(r) == 1 })
        await exchange.lines[0].cut()
        #expect(await says(r.view, "つなぎ直しています"))
        #expect(shown(r) == 1)
        part("pairPage", in: r.view)?.accessibilityIncrement()
        #expect(await exchange.opened(2))
        await exchange.say(["type": "HELLO"])
        await exchange.accept(try await exchange.next("RESUME"), Exchange.place(.follower))
        try await exchange.isSettled()
        #expect(await exchange.heard("TURN").isEmpty)
    }

    /// A folder that this device hides is not there. What it is called must
    /// not show, either.
    @Test func aBookThatIsHiddenHereDoesNotOpen() async throws {
        await bring()
        host.hide(night.root)
        await account.library.refresh()
        exchange.table = Exchange.table([(night.raw, ["p1.png", "p2.png", "p3.png"])])
        try await exchange.read(account.pair, as: .follower)
        let shelves = server.heard.filter { $0.contains("/api/v1/works") }.count
        let r = PairReaderController(account: account), w = try put(r)
        defer { w.isHidden = true; r.willClose(); account.close() }
        #expect(await says(r.view, "この端末では開けない作品です"))
        part("pairPage", in: r.view)?.accessibilityIncrement()
        try await exchange.isSettled()
        #expect(await exchange.heard("TURN").isEmpty)
        _ = part("pairPage", in: r.view)?.accessibilityActivate()
        #expect(await says(r.view, "1 / 2"))
        #expect(shown(r) == nil && !words(r.view).contains { $0.contains("夜汽車") })
        // Nor does it look for the book.
        #expect(!server.heard.contains { $0.contains("/api/v1/book") || $0.contains("/image/") })
        #expect(server.heard.filter { $0.contains("/api/v1/works") }.count == shelves)
        // Unless hidden works are shown.
        account.library.reveal(true)
        #expect(await until(within: 10) { shown(r) == 1 })
        account.library.reveal(false)
        #expect(await says(r.view, "この端末では開けない作品です"))
        #expect(shown(r) == nil)
    }

    /// The other one opens a book that came into the library after this shelf
    /// was drawn.
    @Test func aBookThatIsNewIsLookedFor() async throws {
        let r = try await reader(as: .leader)
        r.willClose()
        let new = LibraryPath("灯台/1.zip"), book = Book(path: new, work: "灯台", label: "", parts: [Part(path: new, title: "", pages: 1)],
                                                        pages: [Page(name: "p1.png", version: "v", width: 800, height: 1200)])
        host.set([Work(id: "灯台", title: "灯台", roots: [new], books: [
            BookSummary(path: new, label: "", pages: 1, cover: new.child("p1.png"), parts: book.parts)])], [book])
        exchange.table = Exchange.table([(new.raw, ["p1.png"])])
        await exchange.sendTable(epoch: 2, version: 2)
        await exchange.say(Exchange.state(8, "reading", epoch: 2, version: 2))
        #expect(await until(within: 5) { account.pair.projection?.chapterFolder == new })
        let again = PairReaderController(account: account), w = try put(again)
        defer { w.isHidden = true; again.willClose(); account.close() }
        #expect(await until(within: 10) { shown(again) == 0 })
        #expect(!words(again.view).contains { $0.contains("開けない") })
    }

    // MARK: Coming and going

    private func root() throws -> (RootController, UIView) {
        Preferences.shared.server = nil
        let root = RootController(), w = try put(root)
        root.enter(account)
        return (root, w)
    }

    @Test func theSharedBookComesUpAndGoesWithThePair() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        #expect(find(UIButton.self, in: root.view).contains { $0.accessibilityIdentifier == "pairBtn" })
        root.open(account.library.works[0], Spot(book: volume, page: 0))
        #expect(root.front is ReaderController)
        try await exchange.read(account.pair, as: .follower)
        #expect(await until(within: 5) { root.front is PairReaderController && root.reader == nil })
        // The one that was open does not come back with the app.
        #expect(account.unfinished == nil)
        // Put aside, it stays there until there is another book.
        root.pairReaderWantsToClose(try #require(root.pairReader))
        #expect(root.front == nil)
        #expect(await says(root.view, "ペアで読書中"))
        await exchange.say(Exchange.state(6, "reading", spread: "s1"))
        #expect(await says(root.view, "ペアで読書中  2 / 4"))
        #expect(root.front == nil)
        #expect(await exchange.heard("SET_ACTIVITY").isEmpty)
        // The other one shifts the pages. That is no other book, whatever
        // round it is, and the one that is read alone meanwhile stays.
        root.open(account.library.works[0], Spot(book: volume, page: 0))
        await exchange.sendTable(epoch: 2, version: 2)
        await exchange.say(Exchange.state(7, "loading", epoch: 2, version: 2, offset: 0))
        await exchange.say(Exchange.state(8, "reading", epoch: 2, version: 2, offset: 0))
        #expect(await until(within: 5) { account.pair.state?.revision == 8 && account.pair.projection != nil })
        try await Task.sleep(for: .milliseconds(100))
        #expect(root.front is ReaderController)
        await exchange.sendTable(epoch: 3, version: 3)
        await exchange.say(Exchange.state(9, "reading", epoch: 3, version: 3, offset: 0))
        #expect(await until(within: 5) { root.pairReader != nil && root.reader == nil })
        await exchange.say(["type": "END", "sessionId": "s1", "reason": "left"])
        #expect(await until(within: 5) { root.front == nil })
        #expect(await says(root.view, "相手がペアを解除しました"))
        #expect(!words(root.view).contains { $0.hasPrefix("ペア：") || $0.hasPrefix("ペアで") })
    }

    @Test func theLeaderPicksTheNextBookOnTheShelf() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.read(account.pair, as: .leader)
        #expect(await until(within: 5) { root.pairReader != nil })
        root.pairReaderWantsToClose(try #require(root.pairReader))
        #expect(try await payload("SET_ACTIVITY")["state"] as? String == "selecting")
        await exchange.say(Exchange.state(6, "selecting", spread: nil))
        #expect(await says(root.view, "次の作品を選ぶか、ここから戻る"))
        // Back to the same one after all.
        let note = try #require(part("pairNote", in: root.view) as? UIButton)
        note.sendActions(for: .primaryActionTriggered)
        #expect(try await payload("SET_ACTIVITY")["state"] as? String == "active")
        await exchange.say(Exchange.state(7, "reading"))
        #expect(await until(within: 5) { root.pairReader != nil })
        root.pairReaderWantsToClose(try #require(root.pairReader))
        await exchange.say(Exchange.state(8, "selecting", spread: nil))
        #expect(await says(root.view, "次の作品を選ぶか、ここから戻る"))
        // Page 5 of the volume is the second one of its second part.
        root.open(account.library.works[0], Spot(book: volume, page: 4))
        let open = try await payload("OPEN_WORK")
        #expect(open["folder"] as? String == parts[1].raw)
        #expect(open["page"] as? [String: String] == ["folder": parts[1].raw, "name": "p2.png"])
        // Not here alone.
        #expect(root.front == nil)
        await exchange.say(Exchange.state(9, "waiting", spread: nil))
        #expect(await says(root.view, "相手がペアから抜けました"))
        #expect(words(root.view).contains("ペア：参加者を待っています"))
        await exchange.refuse(["requestId": try #require(await exchange.heard("OPEN_WORK").last?["requestId"]), "type": "OPEN_WORK"], "broken_archive")
        #expect(await says(root.view, "作品のファイルを読み込めません"))
    }

    /// Before there is a book, the leader is on the shelf, and stays there.
    @Test func theShelfIsNotCoveredWhenTheOtherOneStepsAway() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.pair(account.pair, as: .leader)
        await exchange.say(Exchange.state(2, "paused", epoch: 0, version: 0, spread: nil))
        #expect(await says(root.view, "相手が離席しています"))
        #expect(root.front == nil)
        // One that cannot be opened comes up for a moment only. The reason
        // stays.
        await exchange.say(Exchange.state(3, "loading", epoch: 0, version: 0, spread: nil))
        #expect(await until(within: 5) { root.pairReader != nil })
        await exchange.say(["type": "ERROR", "sessionId": "s1", "code": "broken_archive"])
        await exchange.say(Exchange.state(4, "selecting", epoch: 0, version: 0, spread: nil))
        #expect(await until(within: 5) { root.pairReader == nil })
        #expect(await says(root.view, "作品のファイルを読み込めません"))
    }

    @Test func theFollowerWaitsForTheFirstBook() async throws {
        await bring()
        try await exchange.pair(account.pair, as: .follower)
        await exchange.say(Exchange.state(2, "paused", epoch: 0, version: 0, spread: nil))
        #expect(await until(within: 5) { account.pair.phase == .paused })
        let r = PairReaderController(account: account), w = try put(r)
        defer { w.isHidden = true; r.willClose(); account.close() }
        #expect(await says(r.view, "開始者が作品を選んでいます"))
        #expect(await says(r.view, "相手が離席しています"))
    }

    /// The leader goes back to the book while nobody is there to see it.
    @Test func whoeverReturnsToTheBookStaysInIt() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.read(account.pair, as: .leader)
        #expect(await until(within: 5) { root.pairReader != nil })
        root.pairReaderWantsToClose(try #require(root.pairReader))
        #expect(try await payload("SET_ACTIVITY")["state"] as? String == "selecting")
        await exchange.say(Exchange.state(6, "paused"))
        #expect(await says(root.view, "ペア：相手が離席しています"))
        try #require(part("pairNote", in: root.view) as? UIButton).sendActions(for: .primaryActionTriggered)
        #expect(root.pairReader != nil)
        #expect(try await payload("SET_ACTIVITY")["state"] as? String == "active")
    }

    /// It takes a moment until the line stands again.
    @Test func whatTheLeaderPicksMeanwhileIsForBothAllTheSame() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.read(account.pair, as: .leader)
        #expect(await until(within: 5) { root.pairReader != nil })
        root.pairReaderWantsToClose(try #require(root.pairReader))
        await exchange.say(Exchange.state(6, "selecting", spread: nil))
        #expect(await until(within: 5) { account.pair.phase == .selecting })
        await exchange.lines[0].cut()
        #expect(await until(within: 5) { account.pair.isReconnecting })
        // Only the last one counts.
        for i in 0..<4 { root.open(account.library.works[1], Spot(book: night, page: i % 3)) }
        root.open(account.library.works[0], Spot(book: volume, page: 4))
        #expect(root.front == nil)
        try await exchange.resume()
        #expect(try await payload("OPEN_WORK")["folder"] as? String == parts[1].raw)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await exchange.heard("OPEN_WORK").count == 1 && root.front == nil)
    }

    /// The other one has left by the time the line stands again.
    @Test func whoeverIsLeftAloneHearsWhy() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.pair(account.pair, as: .leader)
        await exchange.lines[0].cut()
        #expect(await until(within: 5) { account.pair.isReconnecting })
        root.open(account.library.works[0], Spot(book: volume, page: 4))
        try await exchange.resume()
        await exchange.say(Exchange.state(4, "waiting", epoch: 0, version: 0, spread: nil))
        #expect(await says(root.view, "相手がペアから抜けました"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(words(root.view).contains { $0.contains("相手がペアから抜けました") })
        #expect(await exchange.heard("OPEN_WORK").isEmpty)
    }

    /// The device is online, and the server is not there.
    @Test func withoutTheServerTheLeaderReadsAlone() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.pair(account.pair, as: .leader)
        await account.library.refresh()
        #expect(!account.library.isStale)
        host.fail(true)
        await exchange.lines[0].cut()
        #expect(await until(within: 5) { account.pair.isReconnecting })
        root.open(account.library.works[0], Spot(book: volume, page: 4))
        #expect(await until(within: 4) { root.front is ReaderController })
    }

    @Test(arguments: [PairRole.leader, .follower]) func theBookCanBeReturnedToWithoutTheLine(_ role: PairRole) async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.read(account.pair, as: role)
        #expect(await until(within: 5) { root.pairReader != nil })
        await exchange.lines[0].cut()
        #expect(await until(within: 5) { account.pair.isReconnecting })
        root.pairReaderWantsToClose(try #require(root.pairReader))
        #expect(root.pairReader == nil)
        try #require(part("pairNote", in: root.view) as? UIButton).sendActions(for: .primaryActionTriggered)
        #expect(root.pairReader != nil)
    }

    /// The leader has hidden works shown, opens one for both, and has them
    /// hidden again.
    @Test func aHiddenBookDoesNotComeBackForTheOtherOne() async throws {
        await bring()
        host.hide(night.root)
        await account.library.refresh()
        account.library.reveal(true)
        #expect(await until(within: 10) { account.library.works.count == 2 })
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        exchange.table = Exchange.table([(night.raw, ["p1.png", "p2.png", "p3.png"])])
        try await exchange.read(account.pair, as: .leader)
        #expect(await until(within: 5) { root.pairReader != nil })
        root.pairReaderWantsToClose(try #require(root.pairReader))
        #expect(try await payload("SET_ACTIVITY")["state"] as? String == "selecting")
        await exchange.say(Exchange.state(6, "selecting", spread: nil))
        #expect(await says(root.view, "ここから戻る"))
        account.library.reveal(false)
        #expect(await says(root.view, "ふたりで読む作品を選んでください"))
        try #require(part("pairNote", in: root.view) as? UIButton).sendActions(for: .primaryActionTriggered)
        try await exchange.isSettled()
        #expect(await exchange.heard("SET_ACTIVITY").count == 1)
        #expect(root.front == nil)
        // Nor does it open for whoever still has a way to it.
        root.open(account.library.works[0], Spot(book: night, page: 0))
        try await exchange.isSettled()
        #expect(await exchange.heard("OPEN_WORK").isEmpty && root.front == nil)
        account.pair.leave()
        root.open(account.library.works[0], Spot(book: night, page: 0))
        #expect(root.front == nil)
        root.open(account.library.works[0], Spot(book: volume, page: 0))
        #expect(root.front is ReaderController)
    }

    /// The list of pages that is kept here may be older than the files.
    @Test func whatIsPickedIsCalledWhatItIsCalledNow() async throws {
        await bring()
        defer { account.close() }
        let old = Book(path: night, work: "夜汽車", label: "", parts: [Part(path: night, title: "", pages: 2)],
                       pages: (1...2).map { Page(name: "old\($0).png", version: "v", width: 800, height: 1200) })
        account.store.keep(old, etag: "old")
        #expect(await account.reference(to: Spot(book: night, page: 2)) == PairPageRef(folder: night, name: "p3.png"))
        // What is kept has to do when no answer comes, and soon.
        host.hold(true)
        let asked = Date()
        #expect(await account.reference(to: Spot(book: night, page: 1)) == PairPageRef(folder: night, name: "old2.png"))
        #expect(Date().timeIntervalSince(asked) < 10)
        host.hold(false)
        host.set([], [])
        #expect(await account.reference(to: Spot(book: night, page: 1)) == PairPageRef(folder: night, name: "old2.png"))
    }

    /// Turned on its side, the device shows the same part of a long page.
    @Test func aLongPageStaysWhereItWasRead() async throws {
        await bring()
        let long = LibraryPath("巻物/1.zip")
        let b = Book(path: long, work: "巻物", label: "", parts: [Part(path: long, title: "", pages: 1)],
                     pages: [Page(name: "p1.png", version: "v", width: 400, height: 12000)])
        host.set([Work(id: "巻物", title: "巻物", roots: [long.root], books: [
            BookSummary(path: long, label: "", pages: 1, cover: long.child("p1.png"), parts: b.parts)])], [b])
        await account.library.refresh()
        exchange.table = Exchange.table([(long.raw, ["p1.png"])])
        try await exchange.read(account.pair, as: .leader)
        let r = PairReaderController(account: account), w = try put(r)
        defer { w.isHidden = true; r.willClose(); account.close() }
        #expect(await until(within: 5) { shown(r) == 0 })
        let face = try #require(find(FaceView.self, in: r.view).first { !$0.isHidden })
        try #require(face.isStrip)
        face.scroll.contentOffset.y = face.scroll.contentSize.height / 2
        let size = r.view.bounds.size
        r.view.autoresizingMask = []
        r.view.frame.size = CGSize(width: size.height, height: size.width)
        r.view.layoutIfNeeded()
        #expect(shown(r) == 0 && abs((face.depth ?? 0) - 0.5) < 0.02)
    }

    @Test func theFollowerReadsAloneMeanwhile() async throws {
        await bring()
        let (root, w) = try root()
        defer { w.isHidden = true; account.close() }
        try await exchange.pair(account.pair, as: .follower)
        #expect(await until(within: 5) { root.pairReader != nil })
        #expect(await says(root.view, "開始者が作品を選んでいます"))
        root.pairReaderWantsToClose(try #require(root.pairReader))
        root.open(account.library.works[0], Spot(book: volume, page: 0))
        #expect(root.front is ReaderController)
        #expect(await exchange.heard("OPEN_WORK").isEmpty)
    }
}
