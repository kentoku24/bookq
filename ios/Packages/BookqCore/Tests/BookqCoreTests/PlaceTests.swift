import Foundation
import Testing
@testable import BookqCore

@Suite struct WayfinderTests {
    private func at(_ p: Int) -> Spot { Spot(book: LibraryPath("a/1"), page: p) }

    @Test func readingMovesThePlaceToContinue() {
        var w = Wayfinder(at: at(3))
        let t1 = w.turn(to: at(4), forward: true)
        #expect(t1)
        #expect(w.kept == at(4) && w.back == nil)
    }

    @Test func lookingSomethingUpKeepsThePlace() {
        var w = Wayfinder(at: at(48))
        w.jump(to: at(5))
        #expect(w.kept == at(48) && w.here == at(5))
        let t2 = w.turn(to: at(6), forward: true)
        #expect(!t2)
        let t3 = w.turn(to: at(5), forward: false)
        #expect(!t3)
        w.jump(to: at(100))
        #expect(w.kept == at(48))
        w.goBack()
        #expect(w.here == at(48) && w.back == nil)
    }

    @Test func readingOnAfterAJumpSettlesThere() {
        var w = Wayfinder(at: at(48))
        w.jump(to: at(5))
        let t4 = w.turn(to: at(6), forward: true)
        #expect(!t4)
        let t5 = w.turn(to: at(7), forward: true)
        #expect(!t5)
        let t6 = w.turn(to: at(8), forward: true)
        #expect(t6)
        #expect(w.kept == at(8) && w.back == nil)
    }

    @Test func goingOnWhereAnotherDeviceStoppedSettlesWithTheFirstTurn() {
        var w = Wayfinder(at: at(3))
        w.jump(to: at(40), sure: true)
        #expect(w.back == at(3))
        let t = w.turn(to: at(41), forward: true)
        #expect(t)
        #expect(w.kept == at(41) && w.back == nil)
    }

    @Test func turningBackToTheOldPlaceEndsTheVisit() {
        var w = Wayfinder(at: at(48))
        w.jump(to: at(47))
        let t7 = w.turn(to: at(48), forward: true)
        #expect(t7)
        #expect(w.back == nil)
    }
}

/// The list of pages changes while someone reads.
@Suite struct RecountTests {
    /// Chapters by name, each with the names of its pages.
    private func book(_ parts: [(String, [String])]) -> Book {
        Book(path: LibraryPath("w"), work: "w", label: "w",
             parts: parts.map { Part(path: LibraryPath("w/\($0.0)"), title: $0.0, pages: $0.1.count) },
             pages: parts.flatMap { $0.1.map { Page(name: $0) } })
    }
    private let four = ["1.jpg", "2.jpg", "3.jpg", "4.jpg"]

    /// Every chapter has a "3.jpg".
    @Test func aPageStaysInItsChapter() {
        let old = book([("1", four), ("3", four)])
        #expect(book([("1", four), ("2", four), ("3", four)]).page(6, of: old) == 10)
        #expect(book([("0", four), ("1", four), ("3", four)]).page(2, of: old) == 6)
        #expect(book([("1", four), ("3", ["0.jpg"] + four)]).page(6, of: old) == 7)
        #expect(old.page(6, of: old) == 6)
    }

    @Test func aPageThatIsGoneLeavesItsPlaceToAnother() {
        let old = book([("1", four), ("3", four)])
        // Other files in the same chapter.
        #expect(book([("1", four), ("2", four), ("3", ["a.webp", "b.webp", "c.webp", "d.webp"])]).page(6, of: old) == 10)
        #expect(book([("1", four), ("2", four), ("3", ["a.webp"])]).page(6, of: old) == 8)
        // No such chapter.
        #expect(book([("1", four), ("2", four)]).page(6, of: old) == 6)
        #expect(book([("1", four)]).page(6, of: old) == 3)
        #expect(book([("1", four)]).page(99, of: old) == 3)
    }

    /// The folder has another name now.
    @Test func aPageWithANameOfItsOwnIsFoundInAnyChapter() {
        let old = book([("a", ["1.jpg", "2.jpg"]), ("b", ["3.jpg", "4.jpg"])])
        #expect(book([("0", ["0.jpg"]), ("a", ["1.jpg", "2.jpg"]), ("c", ["3.jpg", "4.jpg"])]).page(3, of: old) == 4)
    }

    @Test func theWayBackIsCountedAnewToo() {
        var w = Wayfinder(at: Spot(book: LibraryPath("w"), page: 3))
        w.jump(to: Spot(book: LibraryPath("w"), page: 9))
        w.recount(LibraryPath("w")) { $0 + 5 }
        #expect(w.here.page == 14 && w.back?.page == 8)
        w.recount(LibraryPath("other")) { _ in 0 }
        #expect(w.here.page == 14 && w.back?.page == 8)
        // Both are the same page now.
        w.recount(LibraryPath("w")) { _ in 2 }
        #expect(w.here.page == 2 && w.back == nil)
    }
}

@Suite struct ShelfTests {
    private func book(_ p: String, pages: Int = 10, added: Int = 0, parts: [Part]? = nil) -> BookSummary {
        BookSummary(path: LibraryPath(p), label: p, pages: pages, cover: LibraryPath(p + "/1.jpg"),
                    added: added, parts: parts)
    }

    private func shelf(_ works: [Work], _ r: [Reading], resting: [String: Int] = [:]) -> Shelf {
        Shelf(works: works, readings: Dictionary(uniqueKeysWithValues: r.map { ($0.part, $0) }),
              resting: resting)
    }

    private func read(_ p: String, _ page: Int, _ ts: Int, of total: Int = 10) -> Reading {
        Reading(part: LibraryPath(p), page: page, total: total, ts: ts)
    }

    @Test func aWorkContinuesWhereItWasLastRead() {
        let w = Work(id: "w", title: "w", books: [book("w/1"), book("w/2")])
        let s = shelf([w], [read("w/1", 9, 100), read("w/2", 4, 200)])
        #expect(s.reading.map(\.spot) == [Spot(book: LibraryPath("w/2"), page: 4)])
        #expect(s.isDone(w.books[0]) && !s.isDone(w.books[1]))
    }

    @Test func aFinishedVolumeOffersTheNext() {
        let w = Work(id: "w", title: "w", books: [book("w/1"), book("w/2")])
        let s = shelf([w], [read("w/1", 9, 100)])
        #expect(s.reading.first?.spot == Spot(book: LibraryPath("w/2"), page: 0))
        #expect(s.reading.first?.isFresh == true)
    }

    @Test func theNextVolumeGoesOnWhereItWasLeft() {
        let w = Work(id: "w", title: "w", books: [book("w/1"), book("w/2", added: 5)])
        // The second volume was begun, then the first one read once more.
        let s = shelf([w], [read("w/2", 4, 100), read("w/1", 9, 200)])
        #expect(s.start(w) == Spot(book: LibraryPath("w/2"), page: 4))
        #expect(s.reading.first?.isFresh == false && s.reading.first?.at == 200)
        // One that was read to its end begins again.
        let t = shelf([w], [read("w/2", 9, 100), read("w/1", 9, 200)])
        #expect(t.start(w) == Spot(book: LibraryPath("w/2"), page: 0) && t.reading.first?.isFresh == true)
    }

    @Test func aFinishedWorkLeavesUntilANewVolumeArrives() {
        var w = Work(id: "w", title: "w", books: [book("w/1")])
        #expect(shelf([w], [read("w/1", 9, 100)]).reading.isEmpty)
        w.books.append(book("w/2", added: 5))
        #expect(shelf([w], [read("w/1", 9, 100)]).reading.first?.at == 5000)
    }

    @Test func aWorkPutAsideReturnsWhenReadAgain() {
        let w = Work(id: "w", title: "w", books: [book("w/1")])
        #expect(shelf([w], [read("w/1", 3, 100)], resting: ["w": 150]).reading.isEmpty)
        #expect(shelf([w], [read("w/1", 4, 200)], resting: ["w": 150]).reading.count == 1)
    }

    @Test func nothingReadYetMeansTheBeginning() {
        let w = Work(id: "w", title: "w", books: [book("w/1"), book("w/2")])
        let s = shelf([w], [])
        #expect(s.reading.isEmpty)
        #expect(s.start(w) == Spot(book: LibraryPath("w/1"), page: 0))
    }

    @Test func aDamagedVolumeIsPassedOver() {
        let w = Work(id: "w", title: "w", books: [book("w/1", pages: 0), book("w/2"), book("w/3", pages: 0), book("w/4"), book("w/5", pages: 0)])
        #expect(shelf([w], []).start(w)?.book == LibraryPath("w/2"))
        #expect(shelf([w], [read("w/2", 9, 100)]).reading.first?.spot == Spot(book: LibraryPath("w/4"), page: 0))
        #expect(shelf([w], [read("w/2", 9, 100)]).reading.first?.book.path == LibraryPath("w/4"))
        #expect(shelf([w], [read("w/4", 9, 100)]).reading.isEmpty)
        #expect(w.book(before: LibraryPath("w/4"))?.path == LibraryPath("w/2"))
        #expect(w.book(before: LibraryPath("w/2")) == nil)
        #expect(w.damaged(between: LibraryPath("w/2"), and: LibraryPath("w/4")).map(\.label) == ["w/3"])
        #expect(w.damaged(between: LibraryPath("w/4"), and: LibraryPath("w/2")).map(\.label) == ["w/3"])
        #expect(w.damaged(between: LibraryPath("w/4"), and: nil).map(\.label) == ["w/5"])
        let all = Work(id: "x", title: "x", books: [book("x/1", pages: 0)])
        #expect(shelf([all], []).start(all) == nil && all.lastBook == nil)
    }

    @Test func readingOnNeverLeadsToACopy() {
        func copy(_ p: String, of: String?) -> BookSummary {
            BookSummary(path: LibraryPath(p), label: p, kind: "alternate", of: of.map { LibraryPath($0) }, pages: 10, cover: LibraryPath(p + "/1.jpg"))
        }
        let w = Work(id: "w", title: "w", books: [book("w/1"), book("w/2"), book("w/3"), copy("w/2 fix", of: "w/2"), copy("w/x", of: nil)])
        #expect(w.volumes.count == 3 && w.lastBook?.path == LibraryPath("w/3"))
        #expect(shelf([w], [read("w/3", 9, 100)]).reading.isEmpty)
        // One that is being read goes on where it was left ...
        #expect(shelf([w], [read("w/2 fix", 4, 100)]).reading.first?.spot == Spot(book: LibraryPath("w/2 fix"), page: 4))
        // ... and then with what follows the volume it stands for.
        let s = shelf([w], [read("w/2 fix", 9, 100)])
        #expect(s.reading.first?.spot == Spot(book: LibraryPath("w/3"), page: 0))
        #expect(s.isDone(w.books[1]) && !s.isDone(w.books[0]))
        #expect(w.book(after: LibraryPath("w/x")) == nil && w.book(before: LibraryPath("w/2 fix")) == nil)
        // One that stands for no volume leads back to what was read before it.
        let t = shelf([w], [read("w/2", 5, 100), read("w/x", 9, 200)])
        #expect(t.reading.first?.spot == Spot(book: LibraryPath("w/2"), page: 5) && t.reading.first?.at == 200)
        #expect(shelf([w], [read("w/1", 9, 100), read("w/x", 9, 200)]).reading.first?.spot == Spot(book: LibraryPath("w/2"), page: 0))
        #expect(shelf([w], [read("w/3", 9, 100), read("w/x", 9, 200)]).reading.isEmpty)
        #expect(shelf([w], [read("w/x", 9, 200)]).reading.isEmpty)
    }

    @Test func chaptersCountAsPagesOfTheVolume() {
        let parts = [Part(path: LibraryPath("w/1/a"), title: "a", pages: 6),
                     Part(path: LibraryPath("w/1/b"), title: "b", pages: 4)]
        let w = Work(id: "w", title: "w", books: [book("w/1", parts: parts)])
        #expect(shelf([w], [read("w/1/a", 5, 10, of: 6)]).reading.first?.spot.page == 5)
        #expect(shelf([w], [read("w/1/a", 5, 10, of: 6), read("w/1/b", 1, 20, of: 4)])
            .reading.first?.spot.page == 7)
        #expect(shelf([w], [read("w/1/b", 3, 20, of: 4)]).reading.isEmpty)
    }

    /// The last chapter keeps the record of its last page while the first one
    /// is read again.
    @Test func aVolumeOfChaptersThatIsReadAgainIsNotFinished() {
        let parts = [Part(path: LibraryPath("w/1/a"), title: "a", pages: 6),
                     Part(path: LibraryPath("w/1/b"), title: "b", pages: 4)]
        let w = Work(id: "w", title: "w", books: [book("w/1", parts: parts)])
        let end = read("w/1/b", 3, 20, of: 4)
        #expect(shelf([w], [end]).isDone(w.books[0]))
        let s = shelf([w], [read("w/1/a", 2, 30, of: 6), end])
        #expect(!s.isDone(w.books[0]) && s.page(in: w.books[0]) == 2)
        // The last page of any other chapter is not the end.
        #expect(!shelf([w], [read("w/1/a", 5, 30, of: 6), end]).isDone(w.books[0]))
    }
}

/// Works are hidden by the folder, and a folder may hold several.
@Suite struct HidingTests {
    private func work(_ title: String, _ roots: [String]) -> Work {
        Work(id: title, title: title, roots: roots.map { LibraryPath($0) },
             books: [BookSummary(path: LibraryPath("\(roots.first ?? "")/\(title)"), label: title, pages: 1, cover: LibraryPath("c"))])
    }

    @Test func aWorkLeavesWhenAllItsFoldersDo() {
        let w = work("w", ["a", "b"])
        let all = [w, work("in a", ["a"]), work("in both", ["b", "a"]), work("also in c", ["a", "c"]), work("in c", ["c"]), work("nowhere", [])]
        #expect(w.leaving(with: all).map(\.title) == ["in a", "in both"])
        #expect(all[4].leaving(with: all).isEmpty)
    }

    @Test func aWorkThatLosesOnlySomeFoldersStays() {
        let w = work("w", ["a", "b"])
        let all = [w, work("in a", ["a"]), work("also in c", ["a", "c"]), work("in c", ["c"]), work("nowhere", [])]
        #expect(w.thinning(with: all).map(\.title) == ["also in c"])
        #expect(all[1].thinning(with: all).map(\.title) == ["w", "also in c"])
    }

    @Test func aWorkReturnsWithAnyOfItsFolders() {
        let w = work("w", ["a", "b"])
        let all = [work("in a", ["a"]), w, work("also in c", ["c", "b"]), work("in c", ["c"])]
        #expect(w.returning(with: all).map(\.title) == ["in a", "also in c"])
        #expect(all[3].returning(with: all).map(\.title) == ["also in c"])
    }

    @Test func foldersThatLookAlikeAreDifferent() {
        let w = work("w", ["\u{30AC}"]), twin = work("x", ["\u{30AB}\u{3099}"])
        #expect(w.leaving(with: [w, twin]).isEmpty && w.returning(with: [w, twin]).isEmpty)
    }

    @Test func aWorkIsItselfWithAnotherVolumeToo() {
        let w = work("w", ["a"])
        var now = w
        now.books.append(BookSummary(path: LibraryPath("a/2"), label: "2", pages: 1, cover: LibraryPath("c")))
        #expect(w.leaving(with: [now]).isEmpty && w.returning(with: [now]).isEmpty)
    }
}

@Suite struct LibraryPathTests {
    @Test func spellingsThatLookAlikeAreDifferentBooks() {
        let one = LibraryPath("\u{304C}"), two = LibraryPath("\u{304B}\u{3099}")
        #expect(one.raw == two.raw)
        #expect(one != two && Set([one, two]).count == 2)
        #expect(one.urlPath != two.urlPath)
    }

    /// Whole folders are hidden, not whatever begins with the same letters.
    @Test func aBookLiesInTheFoldersAboveIt() {
        let folders: Set = [LibraryPath("潮風"), LibraryPath("棚/夜汽車"), LibraryPath("1.zip"), LibraryPath("\u{304B}\u{3099}")]
        #expect(["潮風/上/1.zip", "棚/夜汽車/1.zip", "棚/夜汽車", "1.zip"].allSatisfy { LibraryPath($0).lies(in: folders) })
        #expect(!["潮風の町/1.zip", "棚/灯台/1.zip", "棚", "夜汽車/1.zip", "\u{304C}/1"].contains { LibraryPath($0).lies(in: folders) })
    }

    /// The same table web, server and Android are held to.
    @Test func urlsMatchTheOtherClients() throws {
        struct Table: Decodable {
            struct Case: Decodable { var name, path, expect: String }
            var cases: [Case]
        }
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../../../api/vectors/encode-path.json")
        let table = try JSONDecoder().decode(Table.self, from: Data(contentsOf: url))
        #expect(!table.cases.isEmpty)
        for c in table.cases { #expect(LibraryPath(c.path).urlPath == c.expect, "\(c.name)") }
    }
}
