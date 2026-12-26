import XCTest
@testable import BookqCore

/// How the pages of one chapter pair up.
final class SpreadsTests: XCTestCase {

    /// Volumes drawn by a program (`scripts/ios-reading-fixture.py` of #747)
    /// and measured by the server, with the pairs they were drawn as.
    private struct Drawn: Decodable {
        struct Page: Decodable { var w, h: Int; var lean, join: Double? }
        var book: String
        var pages: [Page]
        /// One letter a page: alone, wide, right, left.
        var sides: String

        var pairs: [[Int]] {
            var out: [[Int]] = []
            var before: Character = " "
            for (page, side) in sides.enumerated() {
                if side == "L", before == "R" { out[out.count - 1].append(page) } else { out.append([page]) }
                before = side
            }
            return out
        }
    }

    private func drawnVolumes() throws -> [Drawn] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/spreads", withExtension: "json"))
        let books = try JSONDecoder().decode([Drawn].self, from: Data(contentsOf: url))
        XCTAssertEqual(books.count, 77)
        return books
    }

    /// The pairs of a volume as the reader has them, from the answer of
    /// `/api/v1/book` on.
    private func pairsInReader(_ facts: [PageFacts], read direction: ReadingDirection) -> [[Int]] {
        let work = ReaderWork.assemble(
            clickedPath: "V",
            chapters: [ReaderChapter(name: "V", fullPath: "V",
                                     images: facts.map { PageRef(name: $0.name, folder: "V") })],
            pageMode: .spread)
        var evidence = PairEvidence(direction: direction)
        evidence.learn(from: BookFacts(path: "V", pages: facts), chapter: 0, of: work)
        evidence.doublePages = Set(facts.indices.filter { facts[$0].isDoublePage })
        return work.regrouped(longStrips: Set(facts.indices.filter { facts[$0].isLongStrip }),
                              evidence: evidence).spreads
    }

    private func pages(_ facts: [PageFacts]) -> [Spreads.Page] {
        facts.map { .init(lean: $0.lean, join: $0.join, isLone: $0.isDoublePage || $0.isLongStrip) }
    }

    private func plain(_ count: Int, sizes: [Int: (Int, Int)] = [:]) -> [Spreads.Page] {
        pages((0..<count).map {
            let (width, height) = sizes[$0] ?? (1000, 1422)
            return PageFacts(name: "\($0)", width: width, height: height)
        })
    }

    private func pairs(_ pages: [Spreads.Page], hasCover: Bool = true,
                       pins: [Int: PagePin] = [:]) -> [[Int]] {
        Spreads.faces(pages, hasCover: hasCover, pins: pins).map(Array.init)
    }

    func testVolumesPairTheWayTheyWereDrawn() throws {
        for book in try drawnVolumes() {
            XCTAssertEqual(book.pages.count, book.sides.count, book.book)
            let facts = book.pages.enumerated().map { i, page in
                PageFacts(name: "\(i)", width: page.w, height: page.h,
                          lean: page.lean ?? 0, join: page.join ?? 0)
            }
            XCTAssertEqual(pairs(pages(facts)), book.pairs, book.book)
            XCTAssertEqual(pairsInReader(facts, read: .rightToLeft), book.pairs, book.book)
        }
    }

    /// Read from left to right the first page of a pair is the left-hand one.
    func testABookThatOpensToTheLeftPairsByItsOwnHands() throws {
        // The cover, then left, right, left, right … with a numbered corner.
        func leaning(_ first: Double, join: Double) -> [PageFacts] {
            (0..<9).map {
                PageFacts(name: "\($0)", width: 1000, height: 1422,
                          lean: $0 == 0 ? 0 : $0.isMultiple(of: 2) ? -first : first, join: join)
            }
        }
        let drawn = [[0], [1, 2], [3, 4], [5, 6], [7, 8]]
        XCTAssertEqual(pairsInReader(leaning(-1.5, join: 0), read: .leftToRight), drawn)
        XCTAssertEqual(pairsInReader(leaning(1.5, join: 0), read: .rightToLeft), drawn)
        XCTAssertEqual(pairsInReader(leaning(-1.5, join: 0), read: .rightToLeft),
                       [[0], [1], [2, 3], [4, 5], [6, 7], [8]])
        // The edges that the server compared lie outside: chance.
        var chance = leaning(-1.5, join: 0)
        for i in stride(from: 2, to: 9, by: 2) { chance[i].join = 4 }
        XCTAssertEqual(pairsInReader(chance, read: .leftToRight), drawn)

        // Any volume, drawn for the other hand.
        for book in try drawnVolumes() {
            func facts(isMirrored: Bool) -> [PageFacts] {
                book.pages.enumerated().map { i, page in
                    PageFacts(name: "\(i)", width: page.w, height: page.h,
                              lean: (page.lean ?? 0) * (isMirrored ? -1 : 1),
                              join: isMirrored ? page.join ?? 0 : 0)
                }
            }
            XCTAssertEqual(pairsInReader(facts(isMirrored: true), read: .leftToRight),
                           pairsInReader(facts(isMirrored: false), read: .rightToLeft), book.book)
        }
    }

    func testWithoutEvidenceOnlyTheCoverStandsAlone() {
        XCTAssertEqual(pairs(plain(5)), [[0], [1, 2], [3, 4]])
        XCTAssertEqual(pairs(plain(6)), [[0], [1, 2], [3, 4], [5]])
        XCTAssertEqual(pairs(plain(1)), [[0]])
        XCTAssertEqual(pairs([]), [])
    }

    func testADoublePageScanFillsAFace() {
        XCTAssertEqual(pairs(plain(6, sizes: [3: (2000, 1422)])), [[0], [1, 2], [3], [4, 5]])
        // A little wider than high is still one page.
        XCTAssertEqual(pairs(plain(6, sizes: [3: (1040, 1000)])), [[0], [1, 2], [3, 4], [5]])
        XCTAssertEqual(pairs(plain(6, sizes: [3: (1050, 1000)])), [[0], [1, 2], [3, 4], [5]])
        XCTAssertEqual(pairs(plain(6, sizes: [3: (1051, 1000)])), [[0], [1, 2], [3], [4, 5]])
        // Not measured.
        XCTAssertEqual(pairs(plain(6, sizes: [3: (1000, 0)])), [[0], [1, 2], [3, 4], [5]])
    }

    func testALongStripStandsAlone() {
        XCTAssertEqual(pairs(plain(5, sizes: [2: (836, 45_144)])), [[0], [1], [2], [3, 4]])
    }

    func testLaterChaptersAndUnknownVolumesPairFromTheFirstPage() {
        for count in 1...59 {
            let work = ReaderWork.assemble(
                clickedPath: "a",
                chapters: [ReaderChapter(name: "a", fullPath: "a", images: (0..<count).map {
                    PageRef(name: "\($0)", folder: "a")
                })],
                pageMode: .spread)
            let inOrder = stride(from: 0, to: count, by: 2).map { Array($0..<min($0 + 2, count)) }
            XCTAssertEqual(pairs(plain(count), hasCover: false), inOrder, "\(count)")
            XCTAssertEqual(work.spreads, inOrder, "\(count)")
        }
        XCTAssertEqual(pairs(plain(5), hasCover: false), [[0, 1], [2, 3], [4]])
    }

    /// `Spreads.correction` applied to pins there are already.
    private func corrected(_ face: Range<Int>, of count: Int,
                           _ pins: [Int: PagePin] = [:]) -> [Int: PagePin] {
        let fix = Spreads.correction(to: face, pageCount: count)
        return pins.merging(fix.set) { $1 }.filter { !fix.clear.contains($0.key) }
    }

    func testTheReadersWordWinsAndTheRestFollows() {
        XCTAssertEqual(pairs(plain(9), pins: corrected(2..<4, of: 9)),
                       [[0], [1], [2, 3], [4, 5], [6, 7], [8]])
        XCTAssertEqual(pairs(plain(4), hasCover: false, pins: corrected(0..<1, of: 4)),
                       [[0], [1, 2], [3]])

        // Every page says the opposite.
        let against = (0..<9).map { page in
            page == 0 ? Spreads.Page() : page.isMultiple(of: 2)
                ? Spreads.Page(lean: -1.6, join: -1) : Spreads.Page(lean: 1.6, join: 2.5)
        }
        XCTAssertEqual(pairs(against), [[0], [1, 2], [3, 4], [5, 6], [7, 8]])
        XCTAssertEqual(pairs(against, pins: corrected(2..<4, of: 9)),
                       [[0], [1], [2, 3], [4], [5, 6], [7, 8]])

        // The last word counts, whatever was said before.
        for face in [0..<1, 1..<2, 1..<3, 2..<3, 2..<4, 3..<5, 7..<9, 8..<9] {
            for before in [1..<3, 2..<4, 3..<4, 6..<8] {
                let pins = corrected(face, of: 9, corrected(before, of: 9))
                XCTAssertTrue(pairs(against, pins: pins).contains(Array(face)), "\(before), then \(face)")
            }
        }
    }

    func testEveryPageAppearsOnce() {
        for count in 1...29 {
            for wide in 0..<count {
                let chapter = plain(count, sizes: [wide: (2000, 1422)])
                for pinned in 0..<count {
                    for pin in [PagePin.together, .apart] {
                        for hasCover in [true, false] {
                            let faces = pairs(chapter, hasCover: hasCover, pins: [pinned: pin])
                            XCTAssertEqual(faces.flatMap { $0 }, Array(0..<count))
                            XCTAssertTrue(faces.contains([wide]))
                        }
                    }
                }
            }
        }
    }

    func testAlternativesStartWithTheCurrentFace() {
        XCTAssertEqual(Spreads.alternatives(to: 2..<4, in: plain(9)), [2..<4, 3..<5, 1..<3, 2..<3])
        XCTAssertEqual(Spreads.alternatives(to: 0..<1, in: plain(3)), [0..<1, 0..<2])
        XCTAssertEqual(Spreads.alternatives(to: 1..<3, in: plain(6, sizes: [3: (2000, 1422)])),
                       [1..<3, 0..<2, 1..<2, 2..<3])
        // The end of the chapter, and a page that shares its face with none.
        XCTAssertEqual(Spreads.alternatives(to: 8..<9, in: plain(9)), [8..<9, 7..<9])
        XCTAssertEqual(Spreads.alternatives(to: 3..<4, in: plain(6, sizes: [3: (2000, 1422)])), [3..<4])
    }
}
