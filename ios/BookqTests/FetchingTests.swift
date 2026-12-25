import BookqCore
import Foundation
import Testing
@testable import Bookq

/// What is fetched, when, and what of it stays on the device.
@MainActor
@Suite struct FetchingTests {
    private let host = Host(), server: Parrot
    private let one = LibraryPath("潮風/1.zip"), two = LibraryPath("潮風/2.zip")

    init() throws { server = try Parrot { [host] in await host.answer($0) } }

    private func volume(_ path: LibraryPath, _ versions: [String]) -> Book {
        Book(path: path, work: "潮風", label: path == one ? "第1巻" : "第2巻", parts: [Part(path: path, title: "", pages: versions.count)],
             pages: versions.enumerated().map { Page(name: "\($0 + 1).jpg", version: $1, width: 800, height: 1200) })
    }

    private func work(_ books: Book...) -> Work {
        Work(id: "潮風", title: "潮風", books: books.map {
            BookSummary(path: $0.path, label: $0.label, pages: $0.pages.count, cover: $0.path.child("1.jpg"), parts: $0.parts)
        })
    }

    private func refs(_ b: Book) -> [PageRef] { LoadedBook(b, trims: false).refs.compactMap { $0 } }

    private func account() -> Account { Account(credentials: Credentials(server: server.url)) }

    /// The page is on the device.
    private func have(_ page: PageRef, in a: Account) async throws {
        try Data([1]).write(to: a.originals.url(page))
        a.store.addFile(page.name, book: page.book, bytes: 1)
        await a.originals.look()
    }

    private func isOnDisk(_ page: PageRef, _ a: Account) -> Bool {
        FileManager.default.fileExists(atPath: a.originals.url(page).path(percentEncoded: false))
    }

    // MARK: Mobile data

    @Test func theRestOfAVolumeWaitsForALineThatCostsNothing() async throws {
        host.bringPages()
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let o = Originals(directory: home.appending(path: "pages"), previews: home.appending(path: "previews"),
                          store: Store(directory: home), client: Client(server: server.url, bearer: Bearer()) { nil })
        defer { o.close() }
        let pages = refs(volume(one, ["v", "v", "v"]))
        o.network(online: true, expensive: true, constrained: false)
        o.want(zip(pages, [.now, .soon, .rest]).map { Originals.Want(ref: $0, urgency: $1) })
        #expect(await until(within: 10) { o.has(pages[0]) && o.has(pages[1]) })
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.heard.count == 2)
        o.network(online: true, expensive: false, constrained: false)
        #expect(await until(within: 10) { o.has(pages[2]) })
    }

    // MARK: Slow pages

    /// Some archives have to be unpacked from the start for every page.
    @Test func aPageMayTakeTheServerMinutes() {
        let c = Client(server: server.url, bearer: Bearer()) { nil }
        #expect(c.original(one.child("1.jpg"), version: "v").timeoutInterval == 300)
    }

    // MARK: Pages of an earlier state

    @Test func pagesThatWereReplacedLeaveTheDevice() async throws {
        let old = volume(one, ["v", "v"]), new = volume(one, ["w", "v", "w"])
        host.set([work(new)], [new])
        let a = account()
        defer { a.close() }
        a.store.keep(old, etag: "old")
        for p in refs(old) { try await have(p, in: a) }
        await a.library.refresh()
        // On the device, and the list of pages is asked for once more.
        await a.keep([one], true)
        #expect(await until(within: 10) { !a.originals.has(refs(old)[0]) })
        #expect(a.store.usage()[one]?.files == 1 && !isOnDisk(refs(old)[0], a))
        #expect(isOnDisk(refs(new)[1], a) && a.originals.has(refs(new)[1]))
    }

    @Test func pagesThatWereReplacedWhileReadingLeaveTheDevice() async throws {
        let old = volume(one, ["v", "v"]), new = volume(one, ["w", "v"])
        host.set([work(new)], [new])
        let a = account()
        defer { a.close() }
        a.store.keep(old, etag: "old")
        for p in refs(old) { try await have(p, in: a) }
        let s = ReadingSession(account: a, work: work(old), spot: Spot(book: one, page: 0), stamp: nil)
        defer { s.close() }
        #expect(await until(within: 10) { a.store.usage()[one]?.files == 1 })
        #expect(!isOnDisk(refs(old)[0], a) && isOnDisk(refs(old)[1], a))
    }

    @Test func anEmptyListTakesNothingAway() async throws {
        let old = volume(one, ["v", "v"]), page = refs(old)[0]
        let a = account()
        defer { a.close() }
        a.store.keep(old, etag: "old")
        try await have(page, in: a)
        a.store.keep(volume(one, []), etag: "new")
        await a.originals.tidy(one)
        #expect(isOnDisk(page, a) && a.originals.has(page))
    }

    // MARK: Pages that could not be read when the server looked

    @Test func sizesThatWereMissingAreAskedForAgain() async throws {
        let whole = volume(one, ["v", "v"])
        var old = whole
        old.pages[1].width = 0
        old.pages[1].height = 0
        host.set([work(old)], [old])
        let a = account()
        defer { a.close() }
        await a.library.refresh()
        a.store.keep(old, etag: Host.tag(old))
        // The server has nothing new yet.
        await a.keep([one], true)
        #expect(await until(within: 10) { server.heard.contains { $0.contains("/api/v1/book?") } })
        try await Task.sleep(for: .milliseconds(300))
        #expect(a.store.book(one)?.book == old)
        host.set([work(whole)], [whole])
        await a.keep([one], true)
        #expect(await until(within: 10) { a.store.book(one)?.book == whole })
        // And no more once they are here.
        try await Task.sleep(for: .milliseconds(300))
        let asked = server.heard.count { $0.contains("/api/v1/book?") }
        await a.keep([one], true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(server.heard.count { $0.contains("/api/v1/book?") } == asked)
    }

    /// It looks at such a volume anew, and has nothing to say until then.
    @Test func whatIsKnownAboutTheOtherPagesStays() async throws {
        let whole = volume(one, ["v", "v"])
        func without(_ pages: Int..., complete: Bool = true) -> Book {
            var b = whole
            b.complete = complete
            for i in pages { b.pages[i].width = 0; b.pages[i].height = 0 }
            return b
        }
        let old = without(1), a = account()
        defer { a.close() }
        host.set([work(old)], [without(0, 1, complete: false)])
        await a.library.refresh()
        a.store.keep(old, etag: "old")
        await a.keep([one], true)
        #expect(await until(within: 10) { server.heard.contains { $0.contains("/api/v1/book?") } })
        try await Task.sleep(for: .milliseconds(300))
        #expect(a.store.book(one)?.book == old && a.store.book(one)?.etag == "old")
        // Now it cannot read the other one, either.
        host.set([work(old)], [without(0, 1)])
        await a.keep([one], true)
        #expect(await until(within: 10) { a.store.book(one)?.etag == Host.tag(without(0, 1)) })
        #expect(a.store.book(one)?.book == old)
        host.set([work(old)], [without(0)])
        await a.keep([one], true)
        #expect(await until(within: 10) { a.store.book(one)?.book == whole })
    }

    /// The pairs on screen go by what is known about the pages.
    @Test func anOpenBookDoesNotPairAnewWhenTheServerLooksAgain() async throws {
        var b = volume(one, Array(repeating: "v", count: 9))
        for i in 0..<8 { b.pages[i].join = i % 2 == 0 ? 1 : -1 }
        b.pages[8].width = 0
        b.pages[8].height = 0
        var bare = b
        bare.complete = false
        for i in 0..<9 { bare.pages[i] = Page(name: b.pages[i].name, version: "v") }
        func faces(_ b: Book) -> [Face] { var l = LoadedBook(b, trims: false); l.group(paired: true, pins: [:]); return l.faces }
        try #require(faces(b).contains { $0.pages == 4..<6 } && !faces(bare).contains { $0.pages == 4..<6 })
        host.set([work(b)], [bare])
        let a = account()
        defer { a.close() }
        a.store.keep(b, etag: "old")
        let s = ReadingSession(account: a, work: work(b), spot: Spot(book: one, page: 4))
        defer { s.close() }
        s.setPaired(true)
        #expect(s.leaf.face.pages == 4..<6)
        #expect(await until(within: 10) { server.heard.count { $0.contains("/api/v1/book?") } > 1 })
        #expect(s.leaf.face.pages == 4..<6 && s.current.book == b && a.store.book(one)?.book == b)
        // Everything but the first page can be read.
        var now = b
        now.pages[8] = Page(name: "9.jpg", version: "v", width: 800, height: 1200)
        let last = now
        now.pages[0] = bare.pages[0]
        host.set([work(b)], [now])
        #expect(await until(within: 10) { s.current.book == last })
        #expect(s.leaf.face.pages == 4..<6 && a.store.book(one)?.book == last)
    }

    // MARK: A book that was closed

    @Test func whatWasBeingReadGoesOnToTheDeviceWhenTheBookIsClosed() async throws {
        let first = volume(one, ["v", "v", "v"]), second = volume(two, ["v"])
        host.set([work(first, second)], [first, second])
        host.bringPages()
        let a = account()
        defer { a.close() }
        await a.library.refresh()
        // Everything that goes on at the start is over.
        try await Task.sleep(for: .seconds(4))
        a.library.record(first.parts[0], page: 1)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!server.heard.contains { $0.contains("/image/") })
        a.putDown()
        let all = refs(first) + refs(second)
        #expect(await until(within: 10) { all.allSatisfy(a.originals.has) })
    }

    // MARK: Books that were added

    @Test func theShelfShowsWhatWasPutIntoTheFolders() async throws {
        let first = volume(one, ["v"]), second = volume(two, ["v"])
        host.set([work(first)], [first])
        host.add([work(first, second)])
        let a = account()
        defer { a.close() }
        await a.library.refresh()
        #expect(a.library.works.map(\.books.count) == [1])
        #expect(await a.library.lookForMore())
        #expect(a.library.works.map(\.books.count) == [2])
    }

    @Test func aServerThatCannotLookIsNoReasonToKeepTheOldList() async throws {
        let first = volume(one, ["v"]), second = volume(two, ["v"])
        host.set([work(first)], [first])
        let a = account()
        defer { a.close() }
        await a.library.refresh()
        host.set([work(first, second)], [first, second])
        #expect(await !a.library.lookForMore())
        #expect(a.library.works.map(\.books.count) == [2])
    }
}
