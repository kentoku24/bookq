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

    @Test func chaptersCountAsPagesOfTheVolume() {
        let parts = [Part(path: LibraryPath("w/1/a"), title: "a", pages: 6),
                     Part(path: LibraryPath("w/1/b"), title: "b", pages: 4)]
        let w = Work(id: "w", title: "w", books: [book("w/1", parts: parts)])
        #expect(shelf([w], [read("w/1/a", 5, 10, of: 6)]).reading.first?.spot.page == 5)
        #expect(shelf([w], [read("w/1/a", 5, 10, of: 6), read("w/1/b", 1, 20, of: 4)])
            .reading.first?.spot.page == 7)
        #expect(shelf([w], [read("w/1/b", 3, 20, of: 4)]).reading.isEmpty)
    }
}

@Suite struct LibraryPathTests {
    @Test func spellingsThatLookAlikeAreDifferentBooks() {
        let one = LibraryPath("\u{304C}"), two = LibraryPath("\u{304B}\u{3099}")
        #expect(one.raw == two.raw)
        #expect(one != two && Set([one, two]).count == 2)
        #expect(one.urlPath != two.urlPath)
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
