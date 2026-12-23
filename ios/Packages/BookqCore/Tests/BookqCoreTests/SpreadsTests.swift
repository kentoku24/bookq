import CoreGraphics
import Foundation
import Testing
@testable import BookqCore

/// Volumes drawn by `scripts/ios-reading-fixture.py`, measured by the server,
/// with the pairs they were drawn as.
private struct Drawn: Decodable {
    struct P: Decodable { var w, h: Int; var lean, join: Double? }
    var book: String
    var pages: [P]
    /// One letter a page: alone, wide, right, left.
    var sides: String

    var pairs: [[Int]] {
        var out: [[Int]] = []
        for (i, s) in sides.enumerated() {
            if s == "L", let r = out.last, r == [i - 1], Array(sides)[i - 1] == "R" {
                out[out.count - 1].append(i)
            } else {
                out.append([i])
            }
        }
        return out
    }
}

@Suite struct SpreadsTests {
    @Test func volumesPairTheWayTheyWereDrawn() throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/spreads", withExtension: "json"))
        let books = try JSONDecoder().decode([Drawn].self, from: Data(contentsOf: url))
        #expect(books.count > 50)
        for b in books {
            let pages = b.pages.enumerated().map { i, p in
                Page(name: "\(i)", width: p.w, height: p.h, lean: p.lean ?? 0, join: p.join ?? 0)
            }
            let faces = Spreads.faces(pages, measured: true).map { Array($0.pages) }
            #expect(faces == b.pairs, "\(b.book)")
        }
    }

    private func plain(_ n: Int, wide: Set<Int> = []) -> [Page] {
        (0..<n).map { Page(name: "\($0)", width: wide.contains($0) ? 2000 : 1000, height: 1422) }
    }

    @Test func withoutEvidenceOnlyTheCoverStandsAlone() {
        #expect(Spreads.faces(plain(5), measured: false).map(\.count) == [1, 2, 2])
        #expect(Spreads.faces(plain(6), measured: false).map(\.count) == [1, 2, 2, 1])
        #expect(Spreads.faces(plain(1), measured: false).map(\.count) == [1])
        #expect(Spreads.faces([], measured: false).isEmpty)
    }

    @Test func aDoublePageScanFillsAFace() {
        let f = Spreads.faces(plain(6, wide: [3]), measured: false)
        #expect(f.map { Array($0.pages) } == [[0], [1, 2], [3], [4, 5]])
    }

    /// Sizes may come after the reader has turned to a pair guessed without them.
    @Test func aPairWithADoublePageScanCannotStay() {
        let before = plain(8), after = plain(8, wide: [3])
        let guessed = Spreads.faces(before, measured: false)[2]
        #expect(guessed == Face(first: 3, count: 2))
        #expect(Spreads.allows(guessed, in: before))
        #expect(!Spreads.allows(guessed, in: after))
        #expect(!Spreads.allows(Face(first: 2, count: 2), in: after))
        #expect(Spreads.allows(Face(first: 3, count: 1), in: after))
        #expect(Spreads.allows(Face(first: 4, count: 2), in: after))
        #expect(!Spreads.allows(Face(first: 7, count: 2), in: after))
    }

    @Test func aLongStripStandsAlone() {
        var pages = plain(5)
        pages[2].width = 836
        pages[2].height = 45_144
        #expect(pages[2].isStrip && !pages[1].isStrip)
        #expect(Spreads.faces(pages, measured: true).map { Array($0.pages) } == [[0], [1], [2], [3, 4]])
        #expect(!Spreads.allows(Face(first: 1, count: 2), in: pages))
    }

    @Test func theReadersWordWinsAndTheRestFollows() {
        let pages = plain(9)
        let wanted = Face(first: 2, count: 2)
        let fix = Spreads.correction(wanted, pageCount: 9)
        let f = Spreads.faces(pages, measured: false, pins: fix.set)
        #expect(f.contains(wanted))
        #expect(f.map { Array($0.pages) } == [[0], [1], [2, 3], [4, 5], [6, 7], [8]])
    }

    @Test func everyPageAppearsOnce() {
        for n in 1..<30 {
            for w in 0..<n {
                let f = Spreads.faces(plain(n, wide: [w]), measured: true, pins: [n / 2: .together])
                #expect(f.flatMap(\.pages) == Array(0..<n))
            }
        }
    }
}

@Suite struct LayoutTests {
    let phone = CGSize(width: 402, height: 874)
    let tabletWide = CGSize(width: 1376, height: 1032)

    private func page(_ w: Int, _ h: Int, _ m: Margins = .none, join: Double = 0,
                      cuts: [Double] = []) -> Page {
        Page(name: "p", width: w, height: h, trim: m, join: join, cuts: cuts)
    }

    @Test func aSinglePageFillsTheWidthWithoutItsMargins() {
        let m = Margins(left: 0.08, top: 0.06, right: 0.08, bottom: 0.06)
        let pages = Array(repeating: page(1000, 1422, m), count: 10)
        let crop = Cropping(pages: pages)
        let cut = FaceLayout(face: Face(first: 0, count: 1), pages: pages, cropping: crop,
                             in: phone, hairline: 1)
        let whole = FaceLayout(face: Face(first: 0, count: 1), pages: pages, cropping: .off,
                               in: phone, hairline: 1)
        #expect(abs(cut.size.width - phone.width) < 0.01)
        #expect(cut.pages[0].crop.width < 0.9)
        // Taller than the uncut page: the art itself is larger.
        #expect(cut.size.height / cut.pages[0].crop.height > whole.size.height * 1.1)
        #expect(cut.size.height <= phone.height + 0.01)
    }

    @Test func aPairKeepsItsGutterAndItsLevel() {
        let m = Margins(left: 0.08, top: 0.05, right: 0.06, bottom: 0.05)
        let pages = Array(repeating: page(1000, 1422, m), count: 4)
        let l = FaceLayout(face: Face(first: 1, count: 2), pages: pages,
                           cropping: Cropping(pages: pages), in: tabletWide, hairline: 1)
        let right = l.pages[0], left = l.pages[1]
        #expect(right.page == 1 && right.frame.minX > left.frame.maxX)
        #expect(right.frame.minX - left.frame.maxX == 1)
        #expect(right.crop.minX == 0 && abs(left.crop.maxX - 1) < 1e-9)
        #expect(right.crop.minY == left.crop.minY && right.frame.height == left.frame.height)
        #expect(l.size.width <= tabletWide.width + 0.01 && l.size.height <= tabletWide.height + 0.01)
    }

    @Test func aPageAloneBetweenPairsKeepsTheirSize() {
        let m = Margins(left: 0.08, top: 0, right: 0.08, bottom: 0)
        let pages = Array(repeating: page(1000, 1422, m), count: 4), crop = Cropping(pages: pages)
        func height(_ face: Face, _ screen: CGSize) -> CGFloat {
            FaceLayout(face: face, pages: pages, cropping: crop, in: screen, hairline: 0, amongPairs: true).size.height
        }
        #expect(abs(height(Face(first: 0, count: 1), tabletWide) - height(Face(first: 1, count: 2), tabletWide)) < 1)
        // Held upright, half the width would leave most of the screen empty.
        let upright = CGSize(width: tabletWide.height, height: tabletWide.width)
        #expect(height(Face(first: 0, count: 1), upright) > height(Face(first: 1, count: 2), upright) * 1.5)
    }

    @Test func halvesOfOneDrawingTouch() {
        let pages = [page(1000, 1422, join: 4), page(1000, 1422)]
        let l = FaceLayout(face: Face(first: 0, count: 2), pages: pages, cropping: .off,
                           in: tabletWide, hairline: 1)
        #expect(l.pages[0].frame.minX == l.pages[1].frame.maxX)
    }

    @Test func aZoomedPairIsReadRightPageFirstAndDownward() {
        let cuts = [0.33, 0.66]
        let pages = [page(1000, 1422, cuts: cuts), page(1000, 1422, cuts: cuts)]
        let screen = CGSize(width: 874, height: 402)
        let l = FaceLayout(face: Face(first: 0, count: 2), pages: pages, cropping: .off,
                           in: screen, hairline: 1)
        let zoom = screen.width / l.size.width
        let stops = l.stops(zoom: zoom, in: screen, pages: pages)
        #expect(stops.count >= 2)
        #expect(stops.first?.y == 0)
        let end = l.size.height * zoom - screen.height
        #expect(abs((stops.last?.y ?? 0) - end) <= 1)
        let two = l.stops(zoom: zoom * 2, in: screen, pages: pages)
        let half = (l.size.width * zoom * 2 - screen.width) / 2
        // All of the right page before any of the left.
        let firstLeft = two.firstIndex { $0.x < half - 1 } ?? 0
        #expect(two[..<firstLeft].allSatisfy { $0.x >= half - 1 })
        #expect(two[firstLeft...].allSatisfy { $0.x <= half + 1 })
        #expect(two[firstLeft].y < two[firstLeft - 1].y)
    }

    @Test func nothingIsSkippedBetweenStops() {
        let pages = [page(1000, 1422, cuts: [0.2, 0.31, 0.7])]
        let l = FaceLayout(face: Face(first: 0, count: 1), pages: pages, cropping: .off,
                           in: phone, hairline: 1)
        for zoom in stride(from: 1.2, through: 5, by: 0.3) {
            let stops = l.stops(zoom: zoom, in: phone, pages: pages)
            let ys = Set(stops.map(\.y)).sorted()
            #expect(ys.first == 0 || l.size.height * zoom <= phone.height)
            for (a, b) in zip(ys, ys.dropFirst()) { #expect(b - a <= phone.height + 1) }
        }
    }

    @Test func aLongStripIsReadAtFullWidthFromTopToBottom() {
        // A gutter every 1,200 lines or so, none in the lower half.
        let cuts = stride(from: 1150.0, to: 22_000, by: 1200).map { $0 / 45_144 }
        let pages = [page(836, 45_144, cuts: cuts)]
        let l = FaceLayout(face: Face(first: 0, count: 1), pages: pages, cropping: .off, in: phone, hairline: 1, amongPairs: true)
        #expect(l.size.width == phone.width)
        #expect(abs(l.size.height - phone.width * 45_144 / 836) < 0.01)
        let ys = l.stops(zoom: 1, in: phone, pages: pages).map(\.y)
        #expect(ys.first == 0 && abs(ys.last! - (l.size.height - phone.height)) <= 1)
        for (a, b) in zip(ys, ys.dropFirst()) { #expect(b > a && b - a <= phone.height) }
        #expect(ys.count < 45)

        // On its side a tablet shows a whole panel, not a band of one.
        let wide = FaceLayout(face: Face(first: 0, count: 1), pages: pages, cropping: .off, in: tabletWide, hairline: 1)
        #expect(wide.size.width < tabletWide.height)
    }

    @Test func thePiecesOfAStripMeet() {
        let cuts = stride(from: 1150.0, to: 22_000, by: 1200).map { $0 / 45_144 }
        let strip = page(836, 45_144, Margins(left: 0.05, top: 0.01, right: 0.05, bottom: 0.01), cuts: cuts)
        let l = FaceLayout(face: Face(first: 0, count: 1), pages: [strip], cropping: Cropping(pages: [strip]), in: phone, hairline: 1)
        let all = FaceLayout.pieces(of: l.pages[0], page: strip, window: phone.height)
        #expect(all.count > 15)
        #expect(all.first!.crop.minY == l.pages[0].crop.minY && abs(all.last!.crop.maxY - l.pages[0].crop.maxY) < 1e-9)
        for (a, b) in zip(all, all.dropFirst()) {
            #expect(abs(a.crop.maxY - b.crop.minY) < 1e-12 && abs(a.frame.maxY - b.frame.minY) < 1e-6)
            let line = b.crop.minY * 45_144
            #expect(abs(line - line.rounded()) < 1e-6)
        }
        #expect(all.allSatisfy { $0.frame.height <= phone.height * 1.51 && $0.frame.width == phone.width })
        // Any other page is one piece.
        let plain = page(1000, 1422)
        let one = FaceLayout(face: Face(first: 0, count: 1), pages: [plain], cropping: .off, in: phone, hairline: 1)
        #expect(FaceLayout.pieces(of: one.pages[0], page: plain, window: phone.height) == one.pages)
    }
}
