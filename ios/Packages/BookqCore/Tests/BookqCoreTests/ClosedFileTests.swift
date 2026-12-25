import Foundation
import Testing
@testable import BookqCore

/// The server lists a file that it cannot read just now without pages, the
/// same as one that is damaged. What it said before stands in for that.
@Suite struct ClosedFileTests {
    private func book(_ p: String, _ pages: Int, label: String? = nil, kind: String = "volume", of: String? = nil, parts: [(String, Int)]? = nil) -> BookSummary {
        BookSummary(path: LibraryPath(p), label: label ?? p, kind: kind, of: of.map { LibraryPath($0) }, pages: pages,
                    cover: LibraryPath(pages == 0 ? "" : "\(p)/1.jpg"), v: pages == 0 ? "" : "v", added: pages == 0 ? 0 : 5,
                    parts: parts?.map { Part(path: LibraryPath("\(p)/\($0.0)"), title: $0.0, pages: $0.1) })
    }

    private func work(_ books: BookSummary..., id: String = "w") -> Work { Work(id: id, title: id, books: books) }

    private func filled(_ fresh: Work..., from before: [Work], having: [String]? = nil) -> [Work] {
        var c = ClosedFiles()
        c.learn(from: before, to: fresh)
        return c.fill(fresh) { b in having?.contains(b.path.raw) ?? true }
    }

    private func read(_ p: String, _ page: Int, of total: Int) -> [LibraryPath: Reading] {
        [LibraryPath(p): Reading(part: LibraryPath(p), page: page, total: total, ts: 9)]
    }

    @Test func aVolumeKeepsItsPagesWhileItsFileCannotBeRead() {
        let before = work(book("w/1", 10), book("w/2", 180), book("w/3", 10))
        let fresh = work(book("w/1", 12), book("w/2", 0), book("w/3", 10))
        let now = filled(fresh, from: [before])
        #expect(now[0].books.map(\.pages) == [12, 180, 10])
        #expect(now[0].books.map(\.closed) == [nil, LibraryPath("w/2"), nil])
        #expect(now[0].books[1].cover == LibraryPath("w/2/1.jpg") && now[0].books[1].v == "v" && now[0].books[1].added == 5)
        let s = Shelf(works: now, readings: read("w/2", 57, of: 180))
        #expect(s.reading.first?.spot == Spot(book: LibraryPath("w/2"), page: 57))
        #expect(!s.isDone(now[0].books[1]))
    }

    @Test func theOnlyVolumeOfAWorkStaysAmongThoseBeingRead() {
        let now = filled(work(book("w", 0)), from: [work(book("w", 180))])
        #expect(Shelf(works: now, readings: read("w", 57, of: 180)).reading.map(\.spot.page) == [57])
    }

    @Test func chaptersInOneFileAreStillKnown() {
        let before = work(book("w/3.zip", 100, parts: [("a", 40), ("b", 60)]), book("w/4.zip", 100))
        let now = filled(work(book("w/3.zip", 0), book("w/4.zip", 100)), from: [before])
        #expect(now[0].books[0].parts == before.books[0].parts)
        #expect(Shelf(works: now, readings: read("w/3.zip/b", 57, of: 60)).reading.first?.spot
            == Spot(book: LibraryPath("w/3.zip"), page: 97))
    }

    @Test func oneChapterThatCannotBeReadDoesNotShortenTheVolume() {
        let before = work(book("w/1", 30, parts: [("a.zip", 10), ("b.zip", 10), ("c.zip", 10)]))
        let now = filled(work(book("w/1", 20, parts: [("a.zip", 10), ("b.zip", 0), ("c.zip", 10)])), from: [before])
        #expect(now[0].books[0].pages == 30 && now[0].books[0].parts == before.books[0].parts)
        #expect(now[0].books[0].closed == LibraryPath("w/1"))
        // One that was never read before is nothing that is known.
        let more = work(book("w/1", 30, parts: [("a.zip", 10), ("b.zip", 10), ("c.zip", 10), ("d.zip", 0)]))
        #expect(filled(more, from: [before]) == [more])
    }

    /// Pages often lie in a folder in the archive, and count for that.
    @Test func aChapterWithAFolderInItsFileIsMissedToo() {
        let before = work(book("w/1", 20, parts: [("a.zip/a", 10), ("b.zip/b", 10)]))
        let now = filled(work(book("w/1", 10, parts: [("a.zip/a", 10), ("b.zip", 0)])), from: [before])
        #expect(now[0].books[0].pages == 20 && now[0].books[0].parts == before.books[0].parts)
        // Both of them.
        let none = filled(work(book("w/1", 0, parts: [("a.zip", 0), ("b.zip", 0)])), from: [before])
        #expect(none[0].books[0].pages == 20)
    }

    /// Nobody can say now that there are volumes in it.
    @Test func theVolumesInOneFileAreStillThere() {
        let before = work(book("w/all.zip/1", 180), book("w/all.zip/2", 180), book("w/3", 180))
        // As a file without a number it comes last.
        let now = filled(work(book("w/3", 180), book("w/all.zip", 0, kind: "extra")), from: [before])
        #expect(now[0].books.map(\.path) == before.books.map(\.path))
        #expect(now[0].books.map(\.closed) == [LibraryPath("w/all.zip"), LibraryPath("w/all.zip"), nil])
        #expect(Shelf(works: now, readings: read("w/all.zip/2", 57, of: 180)).reading.first?.spot
            == Spot(book: LibraryPath("w/all.zip/2"), page: 57))
        // The work goes by another name without them, and a volume has come.
        let more = filled(work(book("w/3", 180), book("w/4", 180), book("w/all.zip", 0, kind: "extra"), id: "v"), from: [before])
        #expect(more[0].books.map(\.path.raw) == ["w/all.zip/1", "w/all.zip/2", "w/3", "w/4"])
        #expect(Shelf(works: more, readings: read("w/all.zip/2", 179, of: 180)).reading.first?.spot == Spot(book: LibraryPath("w/3"), page: 0))
        // Others stand between them, or before them.
        let mixed = work(book("w/0", 9), book("w/all.zip/1", 9), book("w/2", 9), book("w/all.zip/3", 9), book("w/all.zip/4", 9))
        #expect(filled(work(book("w/0", 9), book("w/2", 9), book("w/all.zip", 0)), from: [mixed])[0].books.map(\.path) == mixed.books.map(\.path))
        // The name of the file has to match as a whole.
        let other = work(book("w/all.zi", 0))
        #expect(filled(other, from: [before]) == [other])
    }

    @Test func aVolumeIsNotListedTwice() {
        let before = work(book("w/1/a.zip", 10), book("w/1/b.zip", 10))
        let now = filled(work(book("w/1", 0), book("w/1/b.zip", 12)), from: [before])
        #expect(now[0].books.map(\.path.raw) == ["w/1/a.zip", "w/1/b.zip"] && now[0].books[1].pages == 12)
    }

    @Test func aFileThatWasNeverReadIsDamaged() {
        let fresh = work(book("w/1", 10), book("w/2", 0))
        #expect(filled(fresh, from: []) == [fresh])
        #expect(filled(fresh, from: [work(book("w/1", 10), book("w/2", 0))]) == [fresh])
    }

    /// Whoever has nothing of a volume could only wait for it.
    @Test func aVolumeThatNobodyHasBegunIsPassedOver() {
        let before = work(book("w/1", 10), book("w/2", 10), book("w/3", 10))
        let fresh = work(book("w/1", 10), book("w/2", 0), book("w/3", 10))
        #expect(filled(fresh, from: [before], having: ["w/1"]) == [fresh])
        // Of several in one file, one is enough: the others are read after it.
        let all = work(book("w/all.zip/1", 10), book("w/all.zip/2", 10))
        #expect(filled(work(book("w/all.zip", 0)), from: [all], having: ["w/all.zip/1"])[0].books.count == 2)
    }

    @Test func aFileThatIsGivenUpIsDamaged() {
        let fresh = [work(book("w/1", 0), book("w/2", 0))]
        var c = ClosedFiles()
        c.learn(from: [work(book("w/1", 10), book("w/2", 10))], to: fresh)
        c.giveUp(LibraryPath("w/1"))
        #expect(c.fill(fresh) { _ in true }[0].books.map(\.pages) == [0, 10])
        // And stays so.
        c.learn(from: fresh, to: fresh)
        #expect(c.fill(fresh) { _ in true }[0].books.map(\.pages) == [0, 10])
    }

    @Test func itLastsUntilTheFileCanBeReadAgain() throws {
        let fresh = [work(book("w/1", 0), book("w/2", 10))], before = [work(book("w/1", 10), book("w/2", 10))]
        var c = ClosedFiles()
        c.learn(from: before, to: fresh)
        // As it is kept on the device.
        let kept = try JSONDecoder().decode(ClosedFiles.self, from: JSONEncoder().encode(c))
        #expect(kept == c && c.books == [LibraryPath("w/1")])
        c.learn(from: fresh, to: fresh)
        #expect(c == kept)
        let again = [work(book("w/1", 11), book("w/2", 10))]
        c.learn(from: fresh, to: again)
        #expect(c.isEmpty && c.fill(again) { _ in true } == again)
        // Nobody but the reader has to know.
        #expect(try JSONDecoder().decode([Work].self, from: JSONEncoder().encode(kept.fill(fresh) { _ in true }))[0].books[0].closed == nil)
    }

    /// Hidden and shown again, or left out by a server that has just started.
    @Test func aFileThatIsNotOnTheListForAWhileIsNotForgotten() {
        let fresh = [work(book("w", 0))]
        var c = ClosedFiles()
        c.learn(from: [work(book("w", 180))], to: fresh)
        c.learn(from: fresh, to: [])
        #expect(c.fill([]) { _ in true } == [])
        c.learn(from: [], to: fresh)
        #expect(c.fill(fresh) { _ in true }[0].books[0].pages == 180)
    }

    /// Begun on another device, which had the pages.
    @Test func whatWasPassedOverComesBackWithAPlaceInIt() {
        let fresh = [work(book("w/1", 10), book("w/2", 0), book("w/3", 10))]
        var c = ClosedFiles()
        c.learn(from: [work(book("w/1", 10), book("w/2", 180), book("w/3", 10))], to: fresh)
        #expect(c.fill(fresh) { _ in false } == fresh)
        let now = c.fill(fresh) { $0.path == LibraryPath("w/2") }
        #expect(Shelf(works: now, readings: read("w/2", 57, of: 180)).reading.first?.spot == Spot(book: LibraryPath("w/2"), page: 57))
    }

    /// The server can read a volume that the list has no pages of yet.
    @Test func chaptersThatAreNotInAVolumeThatOpensAreDamaged() {
        func opened(_ found: [(String, Int)], _ fresh: BookSummary, _ before: BookSummary) -> Bool {
            var c = ClosedFiles()
            c.learn(from: [work(before)], to: [work(fresh)])
            let parts = found.map { Part(path: LibraryPath($0.0), title: "", pages: $0.1) }
            c.opened(Book(path: fresh.path, work: "w", label: "", parts: parts, pages: []), in: [work(fresh)])
            return !c.isEmpty
        }
        let before = book("w/1", 20, parts: [("a.zip", 10), ("b.zip/b", 10)])
        let fresh = book("w/1", 10, parts: [("a.zip", 10), ("b.zip", 0)])
        #expect(opened([("w/1/a.zip", 10), ("w/1/b.zip", 10)], fresh, before))
        #expect(!opened([("w/1/a.zip", 10)], fresh, before))
        #expect(!opened([("w/1/a.zip", 10), ("w/1/b.zip", 0)], fresh, before))
        // One that was damaged all along says nothing.
        let more = book("w/1", 10, parts: [("a.zip", 10), ("b.zip", 0), ("c.zip", 0)])
        #expect(opened([("w/1/a.zip", 10), ("w/1/b.zip", 10)], more, before))
        #expect(opened([("w/1", 10)], book("w/1", 0), before))
    }

    /// With the pages gone, the server has another file read instead.
    @Test func whatIsInAFileIsNotReadASecondTime() {
        let pack = work(book("w/1-5", 900), book("w/6", 180), book("w/3", 180, kind: "alternate"))
        let now = filled(work(book("w/1-5", 0), book("w/3", 180), book("w/6", 180)), from: [pack])[0]
        #expect(now.books.map(\.path) == pack.books.map(\.path) && now.books[2].isCopy)
        #expect(now.book(after: LibraryPath("w/1-5"))?.path == LibraryPath("w/6"))
        // Others may have closed with it, of which there is nothing here.
        let two = filled(work(book("w/1-5", 0), book("w/3", 180), book("w/6", 0)), from: [pack], having: ["w/1-5"])[0]
        #expect(two.books.map(\.path) == pack.books.map(\.path) && two.books[2].isCopy)
        let all = work(book("w/all.zip/1", 180), book("w/all.zip/2", 180), book("w/1", 180, kind: "alternate", of: "w/all.zip/1"))
        let then = filled(work(book("w/1", 180), book("w/all.zip", 0, kind: "extra")), from: [all])[0]
        #expect(then.books.map(\.path) == all.books.map(\.path) && then.volumes.count == 2)
        // Nothing of it is here: then it is read instead.
        let other = filled(work(book("w/1", 180), book("w/all.zip", 0, kind: "extra")), from: [all], having: [])[0]
        #expect(other.volumes.first?.path == LibraryPath("w/1"))
    }

    /// The four volumes, and three of them in one file besides.
    @Test func theOrderIsTheOneFromBefore() {
        let before = work(book("w/1", 180), book("w/2", 180), book("w/3", 180), book("w/4", 180), book("w/1-3", 540, kind: "alternate", of: "w/3"))
        // The server goes over to the three in one.
        let one = [work(book("w/1-3", 540), book("w/1", 0), book("w/4", 180), book("w/2", 180, kind: "alternate"), book("w/3", 180, kind: "alternate"))]
        var c = ClosedFiles()
        c.learn(from: [before], to: one)
        var now = c.fill(one) { _ in true }[0]
        #expect(now.books.map(\.path) == before.books.map(\.path) && now.books.map(\.kind) == before.books.map(\.kind))
        #expect(now.book(after: LibraryPath("w/1"))?.path == LibraryPath("w/2"))
        // Another one closes later. The list from before that is not the order.
        let both = [work(book("w/1", 0), book("w/2", 180), book("w/3", 180), book("w/4", 180), book("w/1-3", 0))]
        c.learn(from: one, to: both)
        now = c.fill(both) { $0.path == LibraryPath("w/1-3") }[0]
        #expect(now.books.map(\.path) == before.books.map(\.path) && now.books.map(\.pages) == before.books.map(\.pages))
        #expect(now.book(after: LibraryPath("w/1-3"))?.path == LibraryPath("w/4"))
        // It is damaged. Then it is better to read what the server has read.
        c.giveUp(LibraryPath("w/1"))
        #expect(c.fill(both) { _ in true }[0].books.map(\.kind) == both[0].books.map(\.kind))
    }

    @Test func aBetterFileOfTheNextVolumeDoesNotEndTheWork() {
        let before = work(book("w/all.zip/1", 180), book("w/all.zip/2", 180), book("w/3", 180), book("w/4", 180))
        let now = filled(work(book("w/all.zip", 0), book("w/3 fix", 180), book("w/4", 180), book("w/3", 180, kind: "alternate", of: "w/3 fix")), from: [before])[0]
        #expect(now.books.map(\.path.raw) == ["w/all.zip/1", "w/all.zip/2", "w/3 fix", "w/4", "w/3"])
    }

    /// The list never has the file itself, only what is in it.
    @Test func whatIsInAFileMayBeAnotherTheNextTime() {
        let closed = [work(book("w/all.zip", 0))]
        let first = [work(book("w/all.zip/1", 180))], second = [work(book("w/all.zip/1", 200), book("w/all.zip/2", 180))]
        var c = ClosedFiles()
        c.learn(from: first, to: closed)
        c.learn(from: closed, to: second)
        #expect(c.isEmpty)
        c.learn(from: second, to: closed)
        #expect(c.fill(closed) { _ in true }[0].books.map(\.pages) == [200, 180])
    }

    /// Another file of the same volume has come, and taken its place.
    @Test func whatItStandsForIsWhatTheServerSaysNow() {
        let before = work(book("w/1", 10, label: "第1巻"), book("w/2", 10))
        let fresh = work(book("w/1 fix", 10, label: "第1巻"), book("w/2", 10), book("w/1", 0, label: "1", kind: "alternate", of: "w/1 fix"))
        let now = filled(fresh, from: [before])[0]
        #expect(now.books.map(\.path.raw) == ["w/1 fix", "w/2", "w/1"])
        #expect(now.books[2].isCopy && now.books[2].of == LibraryPath("w/1 fix") && now.books[2].pages == 10)
        let s = Shelf(works: [now], readings: read("w/1", 5, of: 10))
        #expect(s.reading.first?.spot == Spot(book: LibraryPath("w/1"), page: 5))
        #expect(now.book(after: LibraryPath("w/1"))?.path == LibraryPath("w/2"))
    }
}
