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
