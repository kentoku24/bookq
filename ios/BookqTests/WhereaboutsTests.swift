import BookqCore
import Foundation
import Testing
@testable import Bookq

/// The place to continue, while the library changes and other devices read.
@MainActor
@Suite struct WhereaboutsTests {
    private static let ch = (1...4).map { LibraryPath("潮風/第1巻/第\($0)話") }
    private static let path = LibraryPath("潮風/第1巻"), next = LibraryPath("潮風/第2巻")

    private let host = Host(), server: Parrot, account: Account

    init() throws {
        server = try Parrot { [host] in await host.answer($0) }
        account = Account(credentials: Credentials(server: server.url))
    }

    /// A volume of these chapters, with so many pages each.
    private func volume(_ chapters: [(LibraryPath, Int)], at path: LibraryPath = Self.path) -> Book {
        Book(path: path, work: "潮風", label: path == Self.path ? "第1巻" : "第2巻",
             parts: chapters.map { Part(path: $0.0, title: "", pages: $0.1) },
             pages: chapters.flatMap { (1...$0.1).map { Page(name: "\($0).jpg", version: "v", width: 800, height: 1200) } })
    }

    private func work(_ books: Book...) -> Work {
        Work(id: "潮風", title: "潮風", books: books.map {
            BookSummary(path: $0.path, label: $0.label, pages: $0.pages.count, cover: $0.parts[0].path.child("1.jpg"), parts: $0.parts)
        })
    }

    private func open(_ w: Work, at page: Int, in book: LibraryPath = Self.path, stamp: Int? = nil) -> ReadingSession {
        let s = ReadingSession(account: account, work: w, spot: Spot(book: book, page: page), stamp: stamp)
        s.setPaired(false)
        return s
    }

    private func place(_ s: ReadingSession) -> String {
        let at = s.current.book.locate(s.leaf.face.first)
        return "\(at?.part.path.raw.components(separatedBy: "/").last ?? "?") \((at?.index ?? -1) + 1)" + (s.leaf.isEnd ? " 終" : "")
    }

    private func turn(_ s: ReadingSession, forward: Bool = true) throws {
        s.turned(to: try #require(forward ? s.leaf(after: s.leaf) : s.leaf(before: s.leaf)), forward: forward)
    }

    private func reading(_ part: LibraryPath, _ page: Int, of total: Int, after ms: Int = 0) -> Reading {
        Reading(part: part, page: page, total: total, ts: Clock.stamp() + ms)
    }

    private var newest: Reading? { account.library.readings.values.max { $0.ts < $1.ts } }

    // MARK: A list that has grown

    @Test func aChapterInFrontDoesNotTakeTheReaderAlong() async throws {
        let old = volume([(Self.ch[0], 10), (Self.ch[2], 10)])
        let new = volume([(Self.ch[0], 10), (Self.ch[1], 10), (Self.ch[2], 10)])
        host.set([work(new)], [new])
        account.store.keep(old, etag: "old")
        let s = open(work(old), at: 13)
        defer { s.close(); account.close() }
        #expect(place(s) == "第3話 4")
        try #require(await until(within: 10) { s.current.count == 30 })
        #expect(place(s) == "第3話 4" && s.way.here.page == 23)
    }

    /// The shelf knows of pages that the list on this device does not have.
    @Test func thePageAskedForIsShownOnceItsListIsHere() async throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)])
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        let s = open(work(new), at: 119)
        defer { s.close(); account.close() }
        #expect(s.leaf.face.first == 99 && account.open?.spot.page == 119)
        host.hold(false)
        #expect(await until(within: 10) { s.leaf.face.first == 119 })
        #expect(newest == nil)
        try turn(s)
        #expect(newest?.page == 120)
    }

    /// Someone turns while an old list stands in for the page they want.
    @Test func turningBeforeTheListIsHereKeepsThePlace() async throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)])
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        account.store.write(reading(Self.path, 119, of: 150))
        let s = open(work(new), at: 119)
        defer { s.close(); account.close() }
        try turn(s, forward: false)
        #expect(s.leaf.face.first == 98 && s.way.back?.page == 119)
        host.hold(false)
        try #require(await until(within: 10) { s.current.count == 150 })
        #expect(s.leaf.face.first == 98 && account.store.readings()[Self.path]?.page == 119)
        s.goBack()
        #expect(s.leaf.face.first == 119 && s.way.back == nil)
    }

    /// The same page of the shelf is another one in the old list.
    @Test func thePlaceIsTheOneInItsChapter() async throws {
        let old = volume([(Self.ch[0], 10), (Self.ch[2], 10)])
        let new = volume([(Self.ch[0], 10), (Self.ch[1], 10), (Self.ch[2], 10)])
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        let s = open(work(new), at: 23)
        defer { s.close(); account.close() }
        #expect(place(s) == "第3話 4")
        host.hold(false)
        try #require(await until(within: 10) { s.current.count == 30 })
        #expect(place(s) == "第3話 4")
    }

    /// The list on the device is what the server has, and shorter than the
    /// shelf says: a chapter is gone, and the shelf has not noticed.
    @Test func aPageThatNeverComesIsNotWaitedFor() async throws {
        let now = volume([(Self.path, 100)])
        host.set([], [now])
        let s = open(work(volume([(Self.path, 150)])), at: 119)
        defer { s.close(); account.close() }
        try #require(await until(within: 10) { s.current.count == 100 })
        #expect(s.leaf.face.first == 99 && s.way.here.page == 99)
        try turn(s, forward: false)
        #expect(newest?.page == 98)
    }

    /// The server says that the list here is still the right one.
    @Test func aPageThatNeverComesIsForgottenWithTheAnswer() async throws {
        let now = volume([(Self.path, 100)])
        host.set([], [now])
        let first = open(work(now), at: 0)
        try #require(await until(within: 10) { !first.current.isGuess })
        first.close()
        host.hold(true)
        let s = open(work(volume([(Self.path, 150)])), at: 119)
        defer { s.close(); account.close() }
        #expect(s.leaf.face.first == 99 && s.way.here.page == 119)
        host.hold(false)
        #expect(await until(within: 10) { s.way.here.page == 99 })
        #expect(s.leaf.face.first == 99 && account.open?.spot.page == 99)
    }

    /// The app ends before the list is here.
    @Test func thePageAskedForIsStillWantedAtTheNextLaunch() async throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)])
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        account.store.write(reading(Self.path, 119, of: 150))
        account.library.adopt([reading(Self.path, 119, of: 150, after: 1)])
        let first = open(work(new), at: 119)
        first.close()
        let o = try #require(account.open)
        let s = ReadingSession(account: account, work: work(new), spot: o.spot, back: o.back, stamp: o.stamp)
        defer { s.close(); account.close() }
        #expect(s.leaf.face.first == 99)
        host.hold(false)
        #expect(await until(within: 10) { s.leaf.face.first == 119 })
    }

    /// The phone is further on. Someone turns back before that page is here.
    @Test func turningBackDoesNotLoseThePlaceOfAnotherDevice() async throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)])
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        let s = open(work(new), at: 49, stamp: 1)
        defer { s.close(); account.close() }
        account.library.adopt([reading(Self.path, 119, of: 150)])
        #expect(s.leaf.face.first == 99 && s.way.back?.page == 49)
        try turn(s, forward: false)
        #expect(s.leaf.face.first == 98 && s.way.back?.page == 119)
        host.hold(false)
        try #require(await until(within: 10) { s.current.count == 150 })
        s.goBack()
        #expect(s.leaf.face.first == 119)
    }

    @Test func lookingSomethingUpDoesNotLoseThePlaceOfAnotherDevice() {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)])
        host.hold(true)
        account.store.keep(old, etag: "old")
        let s = open(work(new), at: 49, stamp: 1)
        defer { s.close(); account.close(); host.hold(false) }
        account.library.adopt([reading(Self.path, 119, of: 150)])
        s.jump(to: Spot(book: Self.path, page: 9))
        #expect(s.leaf.face.first == 9 && s.way.back?.page == 119)
    }

    /// What it is called does not depend on whether it is here.
    @Test func theWayBackToAPageThatIsNotHereSaysItsNumber() throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 110)])
        host.hold(true)
        account.store.keep(old, etag: "old")
        account.library.adopt([reading(Self.path, 50, of: 110)])
        let s = open(work(new), at: 50)
        defer { s.close(); account.close(); host.hold(false) }
        try turn(s, forward: false)
        #expect(s.name(try #require(s.way.back)) == "51ページ" && s.origin == 50)
    }

    /// The reader is at the last page of the old list. The phone had been
    /// further on before that, and says so only now.
    @Test func aPlaceBeyondTheEndHereIsOffered() throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)])
        host.hold(true)
        account.store.keep(old, etag: "old")
        let s = open(work(new), at: 98)
        defer { s.close(); account.close(); host.hold(false) }
        try turn(s)
        #expect(newest?.page == 99)
        account.library.adopt([reading(Self.path, 119, of: 150, after: -60000)])
        #expect(s.elsewhere?.spot.page == 119)
    }

    /// Ten pages came in front. The same number is another page before that
    /// and after it; the record says which of the two it was.
    @Test(arguments: [(110, 50), (100, 60)])
    func aPageIsCountedInTheListItWasReadIn(total: Int, page: Int) async throws {
        let old = volume([(Self.path, 100)])
        var new = volume([(Self.path, 110)])
        new.pages = (1...10).map { Page(name: "0-\($0).jpg", version: "v", width: 800, height: 1200) } + old.pages
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        account.library.adopt([reading(Self.path, 50, of: total)])
        let s = open(work(new), at: 50)
        defer { s.close(); account.close() }
        #expect(s.leaf.face.first == 50)
        host.hold(false)
        try #require(await until(within: 10) { s.current.count == 110 })
        #expect(s.leaf.face.first == page && s.way.here.page == page)
    }

    /// Two pages are waited for at the same time.
    @Test func placesThatAreNotHereYetAreToldApart() async throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)])
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        account.library.adopt([reading(Self.path, 50, of: 150)])
        let s = open(work(new), at: 50)
        defer { s.close(); account.close() }
        account.library.adopt([reading(Self.path, 70, of: 150, after: 5)])
        host.hold(false)
        try #require(await until(within: 10) { s.current.count == 150 })
        #expect(s.leaf.face.first == 70 && s.way.back?.page == 50)
    }

    /// The file is being copied, say. The server cannot list it for a while.
    @Test func aVolumeThatCannotBeListedKeepsItsPlace() async throws {
        let old = volume([(Self.path, 100)]), new = volume([(Self.path, 150)]), later = volume([(Self.path, 151)])
        host.set([work(new)], [])
        await account.library.refresh()
        account.store.keep(old, etag: "old")
        let s = open(work(new), at: 119)
        defer { s.close(); account.close() }
        try #require(await until(within: 10) { server.heard.contains { $0.contains("/api/v1/book?") } })
        try await Task.sleep(for: .milliseconds(300))
        #expect(s.way.here.page == 119 && account.open?.spot.page == 119)
        host.set([work(later)], [later])
        await account.library.refresh()
        try #require(await until(within: 10) { s.current.count == 151 })
        #expect(s.leaf.face.first == 119)
    }

    /// The answer was on its way already when the reader closed the book.
    @Test func aBookThatWasClosedStaysClosed() {
        let b = volume([(Self.path, 100)])
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 3)
        defer { account.close() }
        s.close()
        account.putDown()
        s.arrived(volume([(Self.path, 150)]))
        #expect(account.open?.reading == false)
    }

    // MARK: The library changes under an open book

    /// The server was asked for the pages before the chapter came. What it
    /// says then is no reason to give up on the chapter.
    @Test(arguments: [false, true])
    func anAnswerFromBeforeTheChangeDecidesNothing(isKnown: Bool) async throws {
        let old = volume([(Self.ch[0], 3), (Self.ch[1], 3)])
        let new = volume([(Self.ch[0], 3), (Self.ch[1], 3), (Self.ch[2], 3)])
        host.set([work(old)], [old])
        await account.library.refresh()
        if isKnown {
            // The server will say that nothing has changed.
            let first = open(work(old), at: 1)
            try #require(await until(within: 10) { !first.current.isGuess })
            first.close()
        } else {
            account.store.keep(old, etag: "old")
        }
        host.hold(true)
        let before = server.heard.count
        let s = open(work(old), at: 1, stamp: 1)
        defer { s.close(); account.close() }
        try #require(await until(within: 10) { server.heard.dropFirst(before).contains { $0.contains("/api/v1/book?") } })
        try await Task.sleep(for: .milliseconds(100))
        host.set([work(new)], [new])
        account.library.adopt([reading(Self.ch[2], 1, of: 3)])
        try #require(await until(within: 10) { s.way.back?.page == 1 })
        host.hold(false)
        try #require(await until(within: 10) { s.current.count == 9 })
        #expect(place(s) == "第3話 2" && s.way.back?.page == 1)
    }

    /// It was asked for before the shelf knew of the chapter, and has it.
    @Test func aPageThatIsHereIsNotWaitedFor() async throws {
        let old = volume([(Self.ch[0], 3), (Self.ch[1], 3)])
        let new = volume([(Self.ch[0], 3), (Self.ch[1], 3), (Self.ch[2], 3)])
        host.set([work(new)], [new])
        host.hold(true)
        account.store.keep(old, etag: "old")
        let s = open(work(old), at: 1, stamp: 1)
        defer { s.close(); account.close() }
        account.library.adopt([reading(Self.ch[2], 1, of: 3)])
        try #require(await until(within: 10) { s.way.back?.page == 1 })
        s.arrived(new)
        #expect(place(s) == "第3話 2")
        try turn(s)
        #expect(newest?.part == Self.ch[2] && newest?.page == 2)
    }

    /// The volume is opened for the first time, and only the old shelf says
    /// what is in it.
    @Test func aChapterIsFoundInAVolumeThatIsNotHereYet() async throws {
        let old = volume([(Self.ch[0], 10), (Self.ch[2], 10)])
        let new = volume([(Self.ch[0], 10), (Self.ch[1], 10), (Self.ch[2], 10)])
        host.set([work(new)], [new])
        host.hold(true)
        let s = open(work(old), at: 1, stamp: 1)
        defer { s.close(); account.close() }
        account.library.adopt([reading(Self.ch[1], 4, of: 10)])
        try #require(await until(within: 10) { s.way.back?.page == 1 })
        host.hold(false)
        try #require(await until(within: 10) { s.current.count == 30 })
        #expect(place(s) == "第2話 5")
    }

    /// The server says that the old list is still the right one, and by then
    /// the new one is on the device already.
    @Test func aListThatCameByAnotherWayIsTakenToo() async throws {
        let old = volume([(Self.ch[0], 3), (Self.ch[1], 3)])
        let new = volume([(Self.ch[0], 3), (Self.ch[1], 3), (Self.ch[2], 3)])
        host.set([work(old)], [old])
        await account.library.refresh()
        account.store.keep(old, etag: Host.tag(old))
        host.hold(true)
        let s = open(work(old), at: 1, stamp: 1)
        defer { s.close(); account.close() }
        try #require(await until(within: 10) { server.heard.contains { $0.contains("/api/v1/book?") } })
        try await Task.sleep(for: .milliseconds(100))
        host.set([work(new)], [new])
        account.library.adopt([reading(Self.ch[2], 1, of: 3)])
        try #require(await until(within: 10) { s.way.back?.page == 1 })
        account.store.keep(new, etag: Host.tag(new))
        host.hold(false)
        #expect(await until(within: 5) { s.current.count == 9 })
        #expect(place(s) == "第3話 2")
    }

    @Test func anOfferStaysAtItsPageWhenAChapterComesInFront() async throws {
        let old = volume([(Self.ch[0], 10), (Self.ch[2], 10)])
        let new = volume([(Self.ch[0], 10), (Self.ch[1], 10), (Self.ch[2], 10)])
        host.set([work(old)], [old])
        await account.library.refresh()
        account.store.keep(old, etag: "old")
        let s = open(work(old), at: 1)
        defer { s.close(); account.close() }
        try turn(s)
        account.library.adopt([reading(Self.ch[2], 3, of: 10, after: 5)])
        try #require(s.elsewhere?.spot.page == 13)
        host.set([work(new)], [new])
        await account.library.refresh()
        try #require(await until(within: 10) { s.current.count == 30 })
        s.followElsewhere()
        #expect(place(s) == "第3話 4")
    }

    @Test func aChapterThatArrivesIsReadToo() async throws {
        let old = volume([(Self.ch[0], 3), (Self.ch[1], 3)]), second = volume([(Self.next, 5)], at: Self.next)
        host.set([work(old, second)], [old, second])
        await account.library.refresh()
        let s = open(work(old, second), at: 4)
        defer { s.close(); account.close() }
        try #require(await until(within: 10) { !s.current.isGuess })
        let new = volume([(Self.ch[0], 3), (Self.ch[1], 3), (Self.ch[2], 3)])
        host.set([work(new, second)], [new, second])
        await account.library.refresh()
        #expect(await until(within: 10) { s.current.count == 9 })
        #expect(place(s) == "第2話 2")
        for _ in 0..<2 { try turn(s) }
        #expect(place(s) == "第3話 1")
    }

    /// They had read all there was, and see the page that says so.
    @Test func whatArrivesAfterTheEndIsNotPassedOver() async throws {
        let old = volume([(Self.ch[0], 3), (Self.ch[1], 3)])
        host.set([work(old)], [old])
        await account.library.refresh()
        let s = open(work(old), at: 5)
        defer { s.close(); account.close() }
        try #require(await until(within: 10) { !s.current.isGuess })
        try turn(s)
        #expect(place(s) == "第2話 3 終")
        let new = volume([(Self.ch[0], 3), (Self.ch[1], 3), (Self.ch[2], 3)])
        host.set([work(new)], [new])
        await account.library.refresh()
        try #require(await until(within: 10) { s.current.count == 9 })
        #expect(place(s) == "第2話 3")
        try turn(s)
        #expect(place(s) == "第3話 1")
    }

    /// The shelf and the list may disagree for a while. Asking again and
    /// again does not help.
    @Test func aListIsAskedForOncePerChange() async throws {
        let old = volume([(Self.ch[0], 3), (Self.ch[1], 3)])
        host.set([work(old)], [old])
        await account.library.refresh()
        let s = open(work(old), at: 1)
        defer { s.close(); account.close() }
        try #require(await until(within: 10) { !s.current.isGuess })
        try await Task.sleep(for: .milliseconds(300))
        let before = server.heard.filter { $0.contains("/api/v1/book?") }.count
        host.set([work(volume([(Self.ch[0], 3), (Self.ch[1], 4)]))], [old])
        await account.library.refresh()
        try await Task.sleep(for: .seconds(1))
        // The reader and those who keep volumes on the device.
        #expect(server.heard.filter { $0.contains("/api/v1/book?") }.count <= before + 2)
        #expect(place(s) == "第1話 2" && s.current.count == 6)
    }

    // MARK: Other devices

    /// At launch the places arrive before the shelf does.
    @Test func aPlaceInAChapterNobodyHereKnowsIsFollowedOnceItIsKnown() async throws {
        let old = volume([(Self.ch[0], 3), (Self.ch[1], 3)]), second = volume([(Self.next, 5)], at: Self.next)
        let new = volume([(Self.ch[0], 3), (Self.ch[1], 3), (Self.ch[2], 3)])
        account.store.keep(old, etag: "old")
        host.set([work(new, second)], [new, second])
        let s = open(work(old, second), at: 1, stamp: 1)
        defer { s.close(); account.close() }
        account.library.adopt([reading(Self.ch[2], 1, of: 3)])
        #expect(await until(within: 10) { place(s) == "第3話 2" })
        #expect(s.way.back?.page == 1)
        try turn(s)
        #expect(newest?.part == Self.ch[2] && newest?.page == 2)
    }

    /// The old end of the chapter is no longer the end of the volume.
    @Test func aPlaceBeyondTheOldEndDoesNotLeadToTheNextVolume() async throws {
        let old = volume([(Self.path, 10)]), new = volume([(Self.path, 20)]), second = volume([(Self.next, 5)], at: Self.next)
        account.store.keep(old, etag: "old")
        host.set([work(new, second)], [new, second])
        let s = open(work(old, second), at: 3, stamp: 1)
        defer { s.close(); account.close() }
        account.library.adopt([reading(Self.path, 14, of: 20)])
        #expect(await until(within: 10) { s.current.count == 20 && s.leaf.face.first == 14 })
        #expect(s.leaf.book == Self.path)
    }

    /// The shelf here counts other pages than the phone did, and the server
    /// is out of reach. It had been right all the time.
    @Test func aPlaceThatCouldNotBeCheckedIsNotForgotten() async throws {
        let b = volume([(Self.path, 10)])
        host.set([work(b)], [b])
        await account.library.refresh()
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 3, stamp: 1)
        defer { s.close(); account.close() }
        host.fail(true)
        account.library.adopt([reading(Self.path, 7, of: 12)])
        try #require(await until(within: 10) { account.library.isStale })
        try await Task.sleep(for: .milliseconds(200))
        #expect(s.leaf.face.first == 3)
        host.fail(false)
        #expect(await until(within: 10) { s.leaf.face.first == 7 })
    }

    /// Neither the way back nor another device's place leads into a book that
    /// someone hides meanwhile.
    @Test func noWayLeadsToWhatIsHidden() async throws {
        let extra = LibraryPath("増刊/第2巻"), night = LibraryPath("夜汽車/1.zip")
        let a = volume([(Self.path, 10)]), b = volume([(extra, 10)], at: extra), c = volume([(night, 10)], at: night)
        var other = work(c)
        other.id = "夜汽車"
        host.set([work(a, b), other], [a, b, c])
        await account.library.refresh()
        let s = open(try #require(account.library.work(with: extra)), at: 4, in: extra)
        defer { s.close(); account.close() }
        s.jump(to: Spot(book: Self.path, page: 2))
        #expect(s.way.back?.book == extra && account.open?.back?.book == extra)
        host.hide(extra.root)
        await account.library.refresh()
        #expect(await until(within: 10) { s.way.back == nil })
        #expect(s.leaf.book == Self.path && s.leaf.face.first == 2)
        #expect(account.open?.spot == Spot(book: Self.path, page: 2) && account.open?.back == nil)

        account.library.adopt([reading(night, 7, of: 10, after: 1000)])
        #expect(await until(within: 10) { s.elsewhere?.spot.book == night })
        host.hide(extra.root, night.root)
        await account.library.refresh()
        #expect(await until(within: 10) { s.elsewhere == nil })
    }

    /// The reader has turned a page in the meantime.
    @Test func aPlaceThatCouldNotBeCheckedIsOfferedLater() async throws {
        let b = volume([(Self.path, 10)])
        host.set([work(b)], [b])
        await account.library.refresh()
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 3, stamp: 1)
        defer { s.close(); account.close() }
        host.fail(true)
        account.library.adopt([reading(Self.path, 7, of: 12)])
        try #require(await until(within: 10) { account.library.isStale })
        try await Task.sleep(for: .milliseconds(200))
        try turn(s)
        #expect(newest?.page == 4)
        host.fail(false)
        #expect(await until(within: 10) { s.elsewhere?.spot.page == 7 })
        #expect(s.leaf.face.first == 4)
    }

    @Test func aPlaceThatIsKnownIsFollowedAtOnce() {
        let b = volume([(Self.path, 10)])
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 3, stamp: 1)
        defer { s.close(); account.close() }
        account.library.adopt([reading(Self.path, 7, of: 10)])
        #expect(s.leaf.face.first == 7)
    }

    /// Nothing was read here; another device may have gone on in the meantime.
    @Test func goingBackIsNoNews() throws {
        let b = volume([(Self.path, 100)])
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 46)
        defer { s.close(); account.close() }
        try turn(s)
        let was = try #require(newest)
        #expect(was.page == 47)
        s.jump(to: Spot(book: Self.path, page: 9))
        s.goBack()
        #expect(s.leaf.face.first == 47 && newest == was)
        // On foot, too.
        s.jump(to: Spot(book: Self.path, page: 46))
        try turn(s)
        #expect(s.leaf.face.first == 47 && s.way.back == nil && newest == was)
        try turn(s)
        #expect(newest?.page == 48)
    }

    /// They saw where the other device is, and still go back.
    @Test func goingBackAfterReadingElsewhereCounts() throws {
        let b = volume([(Self.path, 100)])
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 46)
        defer { s.close(); account.close() }
        try turn(s)
        s.jump(to: Spot(book: Self.path, page: 9))
        account.library.adopt([reading(Self.path, 79, of: 100, after: 5)])
        #expect(s.elsewhere?.spot.page == 79)
        s.goBack()
        #expect(newest?.page == 47)
    }

    // MARK: The end

    @Test func turningPastTheLastPageFinishesTheVolume() throws {
        let b = volume([(Self.path, 1)])
        account.store.keep(b, etag: "1")
        let w = work(b), s = open(w, at: 0)
        defer { s.close(); account.close() }
        #expect(newest == nil)
        try turn(s)
        #expect(s.leaf.isEnd && account.store.readings()[Self.path]?.page == 0)
        #expect(Shelf(works: [w], readings: account.library.readings).isDone(w.books[0]))
        // Once is enough.
        let was = newest
        try turn(s, forward: false)
        try turn(s)
        #expect(newest == was)
    }

    /// It is not the last one, and has a single page.
    @Test func goingOnToTheNextVolumeFinishesTheOneBefore() throws {
        let one = volume([(Self.path, 1)]), two = volume([(Self.next, 5)], at: Self.next)
        for b in [one, two] { account.store.keep(b, etag: "1") }
        let s = open(work(one, two), at: 0)
        defer { s.close(); account.close() }
        try turn(s)
        #expect(s.leaf.book == Self.next && newest?.part == Self.next)
        #expect(account.store.readings()[Self.path]?.page == 0)
    }

    /// Left at the last page but one, and gone on where two are shown.
    @Test func theLastPairIsReadWhenItIsTurned() throws {
        let b = volume([(Self.path, 9)])
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 7)
        defer { s.close(); account.close() }
        s.setPaired(true)
        #expect(s.leaf.face.pages == 7..<9)
        try turn(s)
        #expect(s.leaf.isEnd && newest?.page == 8)
    }

    /// Looking at the last page is not reading the volume.
    @Test func aGlanceAtTheEndDoesNotFinishTheVolume() throws {
        let b = volume([(Self.path, 100)])
        account.store.keep(b, etag: "1")
        let s = open(work(b), at: 46)
        defer { s.close(); account.close() }
        try turn(s)
        s.jump(to: Spot(book: Self.path, page: 99))
        try turn(s)
        #expect(s.leaf.isEnd && newest?.page == 47 && s.way.back?.page == 47)
        s.goBack()
        #expect(s.leaf.face.first == 47 && !s.leaf.isEnd)
    }
}
