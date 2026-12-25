import BookqCore
import Foundation
import Testing
import UIKit
@testable import Bookq

/// The small pictures of a volume count, and go when the volume goes.
@MainActor
@Suite struct SmallPicturesTests {
    private let server: Parrot
    private let home: URL
    private let store: Store
    private var room: Int { Preferences.shared.roomGB * 1_000_000_000 }

    init() throws {
        server = try Parrot(status: 200, Self.pack)
        home = .applicationSupportDirectory.appending(path: "accounts/\(Digest.of("\(server.url.absoluteString)|"))")
        for d in ["pages", "previews", "covers"] {
            try FileManager.default.createDirectory(at: home.appending(path: d), withIntermediateDirectories: true)
        }
        store = Store(directory: home)
    }

    /// One page, as the server packs them.
    private static let pack = Data([1, 0, 0, 0, 1, 0, 0, 0, 7])

    private func account() -> Account { Account(credentials: Credentials(server: server.url)) }

    private func book(_ path: String, version: String = "v") -> LoadedBook {
        let p = LibraryPath(path)
        return LoadedBook(Book(path: p, work: "a", label: "", parts: [Part(path: p, title: "", pages: 1)],
                               pages: [Page(name: "1.jpg", version: version, width: 800, height: 1200)]), trims: false)
    }

    private func write(_ name: String, in folder: String, _ count: Int = 9) throws {
        try Data(repeating: 7, count: count).write(to: home.appending(path: "\(folder)/\(name)"))
    }

    private func isHere(_ b: LoadedBook) -> Bool {
        FileManager.default.fileExists(atPath: home.appending(path: "previews/\(b.stamp)").path(percentEncoded: false))
    }

    /// Small pictures that are on the device, and take `bytes` as far as
    /// anybody knows.
    private func have(_ b: LoadedBook, bytes: Int = 9) throws {
        store.keep(b.book, etag: "1")
        try write(b.stamp, in: "previews")
        _ = store.addPreview(b.stamp, book: b.book.path, bytes: bytes)
    }

    @Test func aVolumeLeavesWithItsSmallPictures() async throws {
        let b = book("a/1"), page = b.refs[0]!
        try have(b)
        try write(page.name, in: "pages")
        store.addFile(page.name, book: b.book.path, bytes: 9)
        store.setKept(b.book.path, true)
        let a = account()
        defer { a.close() }
        await a.keep([b.book.path], false)
        #expect(!isHere(b) && !a.originals.has(page))
        #expect(store.sizes().isEmpty)
    }

    @Test func smallPicturesOfTheLongestUnreadMakeRoom() async throws {
        let open = book("a/open"), named = book("a/named"), first = book("a/first"), last = book("a/last")
        for (b, bytes) in [(open, room / 4), (named, room * 2), (first, room / 2), (last, room / 2)] { try have(b, bytes: bytes) }
        store.setKept(named.book.path, true)
        try await Task.sleep(for: .seconds(1.1))
        store.touch(last.book.path)
        let a = account()
        defer { a.close() }
        a.originals.want([.init(ref: open.refs[0]!, urgency: .now)])
        #expect(await until(within: 10) { !isHere(first) })
        try await Task.sleep(for: .milliseconds(300))
        #expect(isHere(open) && isHere(named) && isHere(last))
    }

    /// Nobody has a book open, and all of it is on the device since last time.
    @Test func whatIsBeingReadStaysWhenTheAppStarts() async throws {
        let reading = book("a/1"), next = book("a/2"), other = book("b/1")
        try have(reading, bytes: room / 100 * 55)
        try have(next, bytes: room / 100 * 50)
        try have(other, bytes: room / 2)
        store.set("works", [Work(id: "a", title: "a", books: [reading, next].map {
            BookSummary(path: $0.book.path, label: "", pages: 10, cover: $0.book.path.child("1.jpg"))
        })])
        store.write(Reading(part: reading.book.path, page: 3, total: 10, ts: Int(Date().timeIntervalSince1970 * 1000)))
        try await Task.sleep(for: .seconds(1.1))
        // By this alone it would be the last to go.
        store.touch(other.book.path)
        let a = account()
        defer { a.close() }
        #expect(await until(within: 15) { !isHere(other) })
        try await Task.sleep(for: .milliseconds(500))
        #expect(isHere(reading) && isHere(next))
    }

    @Test func nothingIsFetchedAheadThatWouldHaveToGoAgain() async throws {
        let open = book("a/open"), named = book("a/named"), other = book("a/other")
        try have(open, bytes: room * 2)
        store.setKept(named.book.path, true)
        let a = account()
        defer { a.close() }
        a.originals.want([.init(ref: open.refs[0]!, urgency: .rest)])
        a.previews.fetch(other)
        a.previews.fetch(named)
        #expect(await until(within: 10) { isHere(named) })
        try await Task.sleep(for: .milliseconds(300))
        #expect(isHere(open))
        #expect(!server.heard.contains { $0.contains("other") })
    }

    @Test func aChangedVolumeReplacesItsSmallPictures() async throws {
        let old = book("a/1"), new = book("a/1", version: "w")
        try have(old, bytes: 1000)
        let a = account()
        defer { a.close() }
        store.keep(new.book, etag: "2")
        a.previews.load(new)
        #expect(await until(within: 10) { a.previews.jpeg(new, 0) != nil })
        #expect(isHere(new) && !isHere(old))
        #expect(store.sizes() == [new.book.path: Self.pack.count])
    }

    /// The server could not read the page when it made them.
    @Test func aSmallPictureThatIsMissingIsAskedForAgain() async throws {
        let b = book("a/1")
        try have(b)
        try Data([1, 0, 0, 0, 0, 0, 0, 0]).write(to: home.appending(path: "previews/\(b.stamp)"))
        let a = account()
        defer { a.close() }
        a.previews.load(b)
        #expect(await until(within: 10) { a.previews.jpeg(b, 0) != nil })
        #expect(isHere(b) && store.sizes() == [b.book.path: Self.pack.count])
    }

    /// By now the server may be able to read even less.
    @Test func smallPicturesThatAreHereAreNotLostToOnesThatAreNot() async throws {
        let p = LibraryPath("a/1"), pages = (1...3).map { Page(name: "\($0).jpg", version: "v", width: 800, height: 1200) }
        let b = LoadedBook(Book(path: p, work: "a", label: "", parts: [Part(path: p, title: "", pages: 3)], pages: pages), trims: false)
        func pack(_ pages: [UInt8]...) -> Data {
            Data(([pages.count] + pages.map(\.count)).flatMap { [UInt8($0), 0, 0, 0] } + pages.joined())
        }
        let old = pack([1, 1], [], []), file = home.appending(path: "previews/\(b.stamp)")
        for (fresh, all) in [(pack([], [], []), old), (pack([2], [2]), old), (Data([9]), old), (pack([], [3, 3, 3], []), pack([1, 1], [3, 3, 3], []))] {
            try have(b)
            try old.write(to: file)
            let server = try Parrot(status: 200, fresh)
            let client = Client(server: server.url, bearer: Bearer()) { nil }
            let originals = Originals(directory: home.appending(path: "pages"), previews: home.appending(path: "previews"), store: store, client: client)
            let covers = Covers(directory: home.appending(path: "covers"), client: client, originals: originals)
            let previews = Previews(directory: home.appending(path: "previews"), store: store, client: client, originals: originals, covers: covers)
            defer { previews.close(); covers.close(); originals.close() }
            previews.load(b)
            #expect(await until(within: 10) { !server.heard.isEmpty })
            try await Task.sleep(for: .milliseconds(300))
            #expect(try Data(contentsOf: file) == all)
            #expect(previews.jpeg(b, 0) == Data([1, 1]) && previews.lacks(b, 2))
            #expect(previews.lacks(b, 1) == (all == old))
        }
    }

    @Test func smallPicturesOfAnEarlierStateThatComeLateAreNotKept() async throws {
        let old = book("a/1"), new = book("a/1", version: "w")
        try have(new)
        let a = account()
        defer { a.close() }
        a.previews.load(old)
        #expect(await until(within: 10) { a.previews.jpeg(old, 0) != nil })
        #expect(isHere(new) && !isHere(old))
    }

    @Test func everyFileBelongsToAVolumeOfTheLibrary() throws {
        let counted = book("a/1"), uncounted = book("a/2"), changed = book("a/3"), gone = book("b/1")
        let goneWithPages = book("b/2"), goneButNamed = book("b/3")
        for b in [counted, gone, goneWithPages, goneButNamed] { try have(b) }
        store.addFile("page", book: goneWithPages.book.path, bytes: 9)
        store.setKept(goneButNamed.book.path, true)
        // As an app left them that did not count them yet.
        store.keep(uncounted.book, etag: "1")
        store.keep(book("a/3", version: "w").book, etag: "2")
        for b in [uncounted, changed] { try write(b.stamp, in: "previews", 20) }
        try write("nobody knows", in: "previews")
        // The server cannot read an archive with volumes in it just now.
        let inside = book("a/all.zip/1")
        try have(inside)
        let before = Work(id: "a", title: "a", books: [counted, uncounted, changed, inside].map {
            BookSummary(path: $0.book.path, label: "", pages: 1, cover: $0.book.path.child("1.jpg"))
        })
        var work = before
        work.books[3] = BookSummary(path: LibraryPath("a/all.zip"), label: "", pages: 0, cover: LibraryPath(""))
        var closed = ClosedFiles()
        closed.learn(from: [before], to: [work])
        store.keepWorks([work], tag: nil, closed: closed)

        Previews.tidy(home.appending(path: "previews"), store)
        let left = try FileManager.default.contentsOfDirectory(atPath: home.appending(path: "previews").path(percentEncoded: false))
        #expect(Set(left) == Set([counted, uncounted, inside, goneWithPages, goneButNamed].map(\.stamp)))
        #expect(Set(store.previewNames()) == Set(left))
        #expect(store.sizes()[uncounted.book.path] == 20)
    }

    @Test func everyPictureCountsAsUsed() async throws {
        let b = book("a/1")
        try have(b, bytes: 100)
        store.addFile("page", book: b.book.path, bytes: 1000)
        try write("cover", in: "covers", 10)
        let a = account()
        defer { a.close() }
        #expect(await a.used() == 1110)
    }

    @Test func coversNotLookedAtForLongMakeRoom() async throws {
        let file = LibraryPath("a/1/1.jpg"), folder = home.appending(path: "covers")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60), format: format).jpegData(withCompressionQuality: 0.8) { $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60)) }
        let seen = folder.appending(path: Digest.of("\(file.raw)\0v\0400"))
        try picture.write(to: seen)
        try write("unseen", in: "covers", picture.count)
        try write("new", in: "covers", picture.count)
        func date(_ f: URL, _ d: Date) throws { try FileManager.default.setAttributes([.modificationDate: d], ofItemAtPath: f.path(percentEncoded: false)) }
        try date(seen, Date(timeIntervalSinceNow: -9000))
        try date(folder.appending(path: "unseen"), Date(timeIntervalSinceNow: -5000))
        let a = account()
        defer { a.close() }
        #expect(await a.covers.image(file, version: "v") != nil)
        #expect(server.heard.isEmpty)
        Covers.sweep(folder, most: picture.count * 2)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        #expect(Set(left) == [seen.lastPathComponent, "new"])
    }
}
