import BookqCore
import Foundation
import Testing
@testable import Bookq

/// The shelf as the server has it. The first answer can be held back.
private actor Shelves {
    private var works: [Work]
    private(set) var asked = 0
    private var held: CheckedContinuation<Void, Never>?
    private var holds: Bool

    init(_ works: [Work], holds: Bool) { self.works = works; self.holds = holds }

    private struct List: Encodable { var works: [Work] }

    func set(_ new: [Work]) { works = new }
    func release() { holds = false; held?.resume(); held = nil }

    func answer(_ q: Parrot.Question) async -> Data {
        guard q.line.contains("/api/v1/works") else { return Parrot.http(500) }
        asked += 1
        // What it says was true when it was asked.
        let now = works, tag = "\"\(now.map(\.id).joined(separator: ","))\""
        if holds { await withCheckedContinuation { held = $0 } }
        if q.headers["if-none-match"] == tag { return Parrot.http(304) }
        return Parrot.http(200, try! JSONEncoder().encode(List(works: now)), ["ETag": tag])
    }
}

@MainActor
@Suite struct RefreshTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let one = Work(id: "a", title: "a", books: []), other = Work(id: "b", title: "b", books: [])

    private func library(_ s: Shelves) throws -> (Library, Store, Parrot) {
        let server = try Parrot { await s.answer($0) }, store = Store(directory: home)
        return (Library(store: store, client: Client(server: server.url, bearer: Bearer()) { nil }), store, server)
    }

    @Test func whatWasJustHiddenLeavesTheShelf() async throws {
        let shelves = Shelves([one, other], holds: true), (l, _, server) = try library(shelves)
        let early = Task { await l.refresh() }
        #expect(await until(within: 10) { server.heard.count { $0.contains("/api/v1/works") } == 1 })
        // Hidden after the list was made that is on its way.
        await shelves.set([one])
        let changers = (0..<3).map { _ in Task { await l.refreshAfterChange() } }
        let ordinary = Task { await l.refresh() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await shelves.asked == 1)
        await shelves.release()
        await early.value
        await ordinary.value
        for c in changers {
            await c.value
            #expect(l.works.map(\.id) == ["a"])
        }
        // One more for all of them together.
        #expect(await shelves.asked == 2)

        // Nothing under way: one is enough.
        await shelves.set([one, other])
        await l.refreshAfterChange()
        #expect(l.works.map(\.id) == ["a", "b"])
        #expect(await shelves.asked == 3)
        l.close()
    }

    /// Hidden and at once brought back. The list on disk is written later than
    /// the one on the screen, or not at all.
    @Test func theShelfOnDiskDoesNotSpeakForTheOneOnTheScreen() async throws {
        let shelves = Shelves([one, other], holds: false), (l, store, server) = try library(shelves)
        defer { withExtendedLifetime(server) {} }
        await l.refresh()
        #expect(await until(within: 10) { store.value("worksTag") == "\"a,b\"" })
        Outside(home)("CREATE TRIGGER full BEFORE INSERT ON kv BEGIN SELECT RAISE(ABORT,'full'); END")
        await shelves.set([one])
        await l.refreshAfterChange()
        #expect(l.works.map(\.id) == ["a"])
        await shelves.set([one, other])
        await l.refreshAfterChange()
        #expect(l.works.map(\.id) == ["a", "b"])
        l.close()
    }

    // MARK: Hidden works

    /// The server leaves out a folder that is the only one there is: the names
    /// at the top of its library have two parts then.
    @Test func whatLiesDeeperIsHiddenAsWell() async throws {
        let host = Host(), (l, _, server) = try library(host)
        let sea = LibraryPath("漫画/潮風/1.zip"), night = LibraryPath("漫画/夜汽車/1.zip")
        func work(_ p: LibraryPath) -> Work {
            Work(id: p.raw, title: p.raw, roots: [LibraryPath(String(p.raw.dropLast(6)))],
                 books: [BookSummary(path: p, label: "", pages: 9, cover: p.child("1.jpg"))])
        }
        host.set([work(sea), work(night)], [])
        host.hide(LibraryPath("漫画/夜汽車"))
        await l.refresh()
        #expect(l.works.flatMap(\.books).map(\.path) == [sea])
        #expect(l.isConcealed(night) && !l.isConcealed(sea))
        #expect(!server.heard.isEmpty)
        l.close()
    }

    @Test func hiddenWorksAreThereOnlyWhileTheyAreRevealed() async throws {
        let host = Host(), (l, store, server) = try library(host)
        let sea = LibraryPath("潮風/1.zip"), night = LibraryPath("夜汽車/1.zip"), more = LibraryPath("増刊/2.zip")
        func book(_ p: LibraryPath) -> BookSummary { BookSummary(path: p, label: "", pages: 9, cover: p.child("1.jpg")) }
        host.set([Work(id: "潮風", title: "潮風", roots: [sea.root, more.root], books: [book(sea), book(more)]),
                  Work(id: "夜汽車", title: "夜汽車", roots: [night.root], books: [book(night)])], [])
        for p in [sea, night] { store.write(Reading(part: p, page: 3, total: 9, ts: 5)) }
        host.hide(night.root, more.root)
        func launch() -> Library { Library(store: store, client: Client(server: server.url, bearer: Bearer()) { nil }) }
        l.close()

        let one = launch()
        await one.refresh()
        #expect(one.works.map(\.title) == ["潮風"] && one.works[0].books.map(\.path) == [sea])
        #expect(one.shelf.reading.map(\.work.title) == ["潮風"])
        // It does not even ask for them.
        #expect(!server.heard.contains { $0.contains("hidden=only") })
        #expect(one.isConcealed(night) && one.isConcealed(more) && !one.isConcealed(sea))
        // One that is only gone is no secret.
        #expect(!one.isConcealed(LibraryPath("灯台/1.zip")))

        one.reveal(true)
        #expect(await until(within: 10) { one.works.count == 3 })
        #expect(one.works.map(\.isHidden) == [false, true, true])
        #expect(Set(one.works.map(\.id)).count == 3)
        #expect(one.work(with: more)?.books.map(\.path) == [more] && one.work(with: sea)?.books.map(\.path) == [sea])
        #expect(one.shelf.reading.count == 2)
        #expect(!one.isConcealed(night))
        // Another device puts one back.
        host.hide(more.root)
        await one.refresh()
        #expect(one.works.map(\.title) == ["潮風", "夜汽車", "潮風"] && one.works.map(\.isHidden) == [false, false, true])
        host.hide(night.root, more.root)
        await one.refresh()

        one.reveal(false)
        #expect(one.works.map(\.title) == ["潮風"] && one.shelf.reading.count == 1)
        #expect(one.isConcealed(night))
        one.reveal(true)
        one.close()

        // Nobody asked the app that starts now, and the server is away.
        host.fail(true)
        let two = launch()
        #expect(!two.isRevealed && two.isConcealed(night))
        await two.restored()
        #expect(two.works.map(\.title) == ["潮風"])
        two.reveal(true)
        #expect(two.works.count == 3)
        #expect(await until(within: 10) { two.isStale })
        // The server is back.
        host.fail(false)
        host.hide()
        #expect(await until(within: 10) { two.works.count == 2 && !two.works.contains(where: \.isHidden) })
        two.close()
    }

    // MARK: Files that cannot be read just now

    private let two = LibraryPath("潮風/2.zip")

    private func volume(_ n: Int, pages: Int = 180) -> BookSummary {
        BookSummary(path: LibraryPath("潮風/\(n).zip"), label: "第\(n)巻", pages: pages, cover: LibraryPath(pages == 0 ? "" : "潮風/\(n).zip/1.jpg"))
    }
    private func shelf(_ books: BookSummary...) -> [Work] { [Work(id: "潮風", title: "潮風", books: books)] }

    private func library(_ h: Host) throws -> (Library, Store, Parrot) {
        let server = try Parrot { await h.answer($0) }, store = Store(directory: home)
        return (Library(store: store, client: Client(server: server.url, bearer: Bearer()) { nil }), store, server)
    }

    private func place(_ l: Library) -> Spot? { l.shelf.reading.first?.spot }

    @Test func thePlaceStaysWhileItsFileCannotBeRead() async throws {
        let host = Host(), server = try Parrot { await host.answer($0) }, store = Store(directory: home)
        func launch() -> Library { Library(store: store, client: Client(server: server.url, bearer: Bearer()) { nil }) }
        let here = Spot(book: two, page: 57), next = Spot(book: LibraryPath("潮風/3.zip"), page: 0)
        store.write(Reading(part: two, page: 57, total: 180, ts: 9))
        host.set(shelf(volume(1), volume(2), volume(3)), [])
        host.close(two)
        let first = launch()
        await first.refresh()
        #expect(place(first) == here && first.work(with: two)?.books[1].closed == nil)
        #expect(await until(within: 10) { store.value("worksTag") as String? != nil })
        first.close()

        // The app starts anew, and this is the first it hears.
        let l = launch()
        host.set(shelf(volume(1), volume(2, pages: 0), volume(3)), [])
        await l.refresh()
        #expect(place(l) == here && l.work(with: two)?.books[1].closed == two)
        // Asked about it, the server cannot say more. Neither does the list.
        #expect(await until(within: 10) { server.heard.contains { $0.contains("/api/v1/book?") } })
        try await Task.sleep(for: .milliseconds(300))
        await l.refresh()
        #expect(place(l) == here)
        #expect(server.heard.count { $0.contains("/api/v1/works") } == 3)
        // Out of reach of the server, too.
        let away = Library(store: store, client: Client(server: URL(string: "http://127.0.0.1:9")!, bearer: Bearer()) { nil })
        await away.restored()
        #expect(place(away) == here)
        away.close()

        // It is damaged after all.
        host.close()
        await l.refresh()
        #expect(await until(within: 10) { place(l) == next })
        try await Task.sleep(for: .milliseconds(300))
        let asked = server.heard.count
        await l.refresh()
        try await Task.sleep(for: .milliseconds(300))
        #expect(place(l) == next && server.heard.count == asked + 1)

        // Someone put in a new one.
        host.set(shelf(volume(1), volume(2, pages: 181), volume(3)), [])
        await l.refresh()
        #expect(place(l) == here && l.work(with: two)?.books[1].pages == 181)
        l.close()
    }

    @Test func aFileThatCanBeReadAgainIsTakenAsItIs() async throws {
        let host = Host(), (l, _, server) = try library(host)
        defer { withExtendedLifetime(server) {} }
        host.set(shelf(volume(1), volume(2)), [])
        await l.refresh()
        l.record(Part(path: two, title: "", pages: 180), page: 57)
        host.set(shelf(volume(1), volume(2, pages: 0)), [])
        host.close(two)
        await l.refresh()
        #expect(l.work(with: two)?.books[1].closed == two)
        // The server has read it, and says so when it is asked about it.
        let now = Book(path: two, work: "潮風", label: "第2巻", parts: [Part(path: two, title: "", pages: 1)], pages: [Page(name: "1.jpg")])
        host.set(shelf(volume(1), volume(2, pages: 179)), [now])
        host.close()
        await l.refresh()
        #expect(l.work(with: two)?.books[1].closed == nil && l.work(with: two)?.books[1].pages == 179)
        l.close()
    }

    /// A server that has just started has the list of the last time.
    @Test func theListMayLagBehindAFileThatCanBeReadAgain() async throws {
        let host = Host(), (l, _, server) = try library(host)
        host.set(shelf(volume(1), volume(2), volume(3)), [])
        await l.refresh()
        l.record(Part(path: two, title: "", pages: 180), page: 57)
        let now = Book(path: two, work: "潮風", label: "第2巻", parts: [Part(path: two, title: "", pages: 1)], pages: [Page(name: "1.jpg")])
        host.set(shelf(volume(1), volume(2, pages: 0), volume(3)), [now])
        await l.refresh()
        #expect(await until(within: 10) { server.heard.count { $0.contains("/api/v1/works") } == 3 })
        try await Task.sleep(for: .milliseconds(300))
        // Asked once more, and not again and again.
        #expect(server.heard.count { $0.contains("/api/v1/works") } == 3)
        #expect(place(l) == Spot(book: two, page: 57) && l.work(with: two)?.books[1].closed == two)
        host.set(shelf(volume(1), volume(2), volume(3)), [now])
        await l.refresh()
        #expect(place(l) == Spot(book: two, page: 57) && l.work(with: two)?.books[1].closed == nil)
        l.close()
    }

    @Test func aVolumeThatWasPassedOverIsThereWhenAnotherDeviceHasBegunIt() async throws {
        let host = Host(), (l, _, server) = try library(host)
        defer { withExtendedLifetime(server) {} }
        host.set(shelf(volume(1), volume(2), volume(3)), [])
        await l.refresh()
        l.record(Part(path: LibraryPath("潮風/1.zip"), title: "", pages: 180), page: 179)
        host.set(shelf(volume(1), volume(2, pages: 0), volume(3)), [])
        host.close(two)
        await l.refresh()
        #expect(place(l) == Spot(book: LibraryPath("潮風/3.zip"), page: 0))
        var heard: Spot?
        l.moved.listen(server) { [unowned l] _ in heard = l.shelf.reading.first?.spot }
        l.adopt([Reading(part: two, page: 57, total: 180, ts: Clock.stamp() + 1000)])
        #expect(place(l) == Spot(book: two, page: 57) && heard == place(l))
        l.close()
    }

    /// Its pages may all be on the device.
    @Test(arguments: [false, true])
    func aVolumeThatWasNotBegunIsPassedOverUnlessItIsHere(isHere: Bool) async throws {
        let host = Host(), (l, store, server) = try library(host)
        defer { withExtendedLifetime(server) {} }
        host.set(shelf(volume(1), volume(2), volume(3)), [])
        await l.refresh()
        if isHere {
            store.keep(Book(path: two, work: "潮風", label: "第2巻", parts: [Part(path: two, title: "", pages: 1)], pages: [Page(name: "1.jpg")]), etag: "1")
        }
        host.set(shelf(volume(1), volume(2, pages: 0), volume(3)), [])
        host.close(two)
        await l.refresh()
        #expect(l.works[0].book(after: LibraryPath("潮風/1.zip"))?.label == (isHere ? "第2巻" : "第3巻"))
        l.close()
    }

    @Test func aLongListOfWorksIsCutShort() {
        let works = ["潮風", "夜汽車", "灯台", "岬", "港"].map { Work(id: $0, title: $0, books: []) }
        #expect(Array(works.prefix(1)).names == "「潮風」")
        #expect(Array(works.prefix(3)).names == "「潮風」「夜汽車」「灯台」")
        #expect(works.names == "「潮風」「夜汽車」「灯台」ほか 2 作品")
    }
}
