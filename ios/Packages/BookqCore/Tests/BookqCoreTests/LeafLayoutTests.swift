import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import BookqCore

/// Pins which page is on which face of a sheet, where the spine is, and that
/// both ends of a turn put every page exactly where it rests.
final class LeafLayoutTests: XCTestCase {
    private let screen = CGSize(width: 1000, height: 700)
    private let gap: CGFloat = 1

    private func spread(_ pages: [Int], ratio: CGFloat = 0.7,
                        _ direction: ReadingDirection = .rightToLeft,
                        in size: CGSize? = nil) -> LeafLayout.Spread {
        let size = size ?? screen
        return .init(pages: pages, frames: SpreadPlacement.frames(
            aspectRatios: pages.map { _ in ratio }, direction: direction,
            in: CGRect(origin: .zero, size: size), gap: gap, scale: 2))
    }

    private func layout(_ low: LeafLayout.Spread, _ high: LeafLayout.Spread,
                        _ direction: ReadingDirection = .rightToLeft,
                        width: CGFloat = 1000) throws -> LeafLayout {
        try XCTUnwrap(LeafLayout(from: low, to: high, direction: direction,
                                 screenWidth: width, gap: gap))
    }

    /// Screen x range of a print lying on the side the sheets leave (or, for
    /// `turned`, come down on) with the spine at `spine`.
    private func onScreen(_ print: LeafPrint, spine: Double, turned: Bool,
                          _ direction: ReadingDirection, width: Double = 1000)
        -> (minX: Double, maxX: Double) {
        let a = turned ? spine + print.minU : spine - print.maxU
        let b = turned ? spine + print.maxU : spine - print.minU
        return direction == .rightToLeft ? (a, b) : (width - b, width - a)
    }

    // MARK: - Placement

    func testDoubleSpreadPutsTheFirstPageOnTheReadingSide() {
        let box = CGRect(origin: .zero, size: screen)
        let manga = SpreadPlacement.frames(aspectRatios: [0.7, 0.7], direction: .rightToLeft,
                                           in: box, gap: 1, scale: 2)
        XCTAssertGreaterThan(manga[0].minX, manga[1].maxX - 0.001)
        XCTAssertEqual(manga[0].minX - manga[1].maxX, 1, accuracy: 0.51)
        XCTAssertEqual(manga[0].height, 700)
        let comic = SpreadPlacement.frames(aspectRatios: [0.7, 0.7], direction: .leftToRight,
                                           in: box, gap: 1, scale: 2)
        XCTAssertLessThan(comic[0].maxX, comic[1].minX + 0.001)
        XCTAssertEqual(SpreadPlacement.frames(aspectRatios: [], direction: .rightToLeft,
                                              in: box, gap: 1, scale: 2), [])
        XCTAssertEqual(SpreadPlacement.frames(aspectRatios: [1], direction: .rightToLeft,
                                              in: .zero, gap: 1, scale: 2), [])
    }

    func testFramesAreOnWholePixels() {
        for ratio in [CGFloat(0.63), 0.7071, 1.43] {
            for frame in SpreadPlacement.frames(aspectRatios: [ratio, 0.66], direction: .rightToLeft,
                                                in: CGRect(x: 1.0 / 6, y: 0, width: 393, height: 852),
                                                gap: 1.0 / 3, scale: 3) {
                for edge in [frame.minX, frame.maxX, frame.minY, frame.maxY] {
                    XCTAssertEqual((edge * 3).rounded(), edge * 3, accuracy: 1e-6)
                }
            }
        }
    }

    // MARK: - Faces

    func testDoubleToDouble() throws {
        for direction in ReadingDirection.allCases {
            let low = spread([2, 3], direction), high = spread([4, 5], direction)
            let leaf = try layout(low, high, direction)
            XCTAssertEqual(leaf.covered?.page, 2)
            XCTAssertEqual(leaf.front.page, 3)
            XCTAssertEqual(leaf.back?.page, 4)
            XCTAssertEqual(leaf.revealed?.page, 5)
            XCTAssertEqual(leaf.spineStart, 500, accuracy: 0.5)
            XCTAssertEqual(leaf.spineStart, leaf.spineEnd)
            check(leaf, low, high, direction)
        }
    }

    func testCoverOpensTheBook() throws {
        for direction in ReadingDirection.allCases {
            let low = spread([1], direction), high = spread([2, 3], direction)
            let leaf = try layout(low, high, direction)
            XCTAssertNil(leaf.covered)
            XCTAssertEqual(leaf.front.page, 1)
            XCTAssertEqual(leaf.back?.page, 2)
            XCTAssertEqual(leaf.revealed?.page, 3)
            // The closed book lies in the middle, its spine at the side; open,
            // the spine is in the middle.
            XCTAssertEqual(leaf.spineStart, 500 + 245, accuracy: 1)
            XCTAssertEqual(leaf.spineEnd, 500, accuracy: 1)
            check(leaf, low, high, direction)
        }
    }

    func testLastSinglePageIsTheBackOfItsSheet() throws {
        for direction in ReadingDirection.allCases {
            let low = spread([6, 7], direction), high = spread([8], direction)
            let leaf = try layout(low, high, direction)
            XCTAssertEqual(leaf.covered?.page, 6)
            XCTAssertEqual(leaf.front.page, 7)
            XCTAssertEqual(leaf.back?.page, 8)
            XCTAssertNil(leaf.revealed)
            XCTAssertEqual(leaf.spineEnd, 500 - 245, accuracy: 1)
            check(leaf, low, high, direction)
        }
    }

    func testSinglePagesAreALoosePad() throws {
        let phone = CGSize(width: 400, height: 860)
        for direction in ReadingDirection.allCases {
            let low = spread([7], direction, in: phone), high = spread([8], direction, in: phone)
            let leaf = try layout(low, high, direction, width: 400)
            XCTAssertEqual(leaf.front.page, 7)
            XCTAssertNil(leaf.back, "blank")
            XCTAssertEqual(leaf.revealed?.page, 8)
            XCTAssertNil(leaf.covered)
            XCTAssertEqual(leaf.spineStart, 400)
            XCTAssertEqual(leaf.spineEnd, 400)
            // Turned over, the sheet is off the screen.
            XCTAssertEqual(leaf.path.end, 800, accuracy: 0.5)
            check(leaf, low, high, direction, width: 400)
        }
    }

    /// At both ends of the turn every page is where its spread rests.
    private func check(_ leaf: LeafLayout, _ low: LeafLayout.Spread, _ high: LeafLayout.Spread,
                       _ direction: ReadingDirection, width: Double = 1000,
                       line: UInt = #line) {
        func same(_ print: LeafPrint?, spine: Double, turned: Bool, _ spread: LeafLayout.Spread) {
            guard let print else { return }
            guard let i = spread.pages.firstIndex(of: print.page) else {
                return XCTFail("page \(print.page) is not on the spread", line: line)
            }
            let frame = spread.frames[i]
            let x = onScreen(print, spine: spine, turned: turned, direction, width: width)
            XCTAssertEqual(x.minX, Double(frame.minX), accuracy: 1e-9, line: line)
            XCTAssertEqual(x.maxX, Double(frame.maxX), accuracy: 1e-9, line: line)
            XCTAssertEqual(print.minY, Double(frame.minY), accuracy: 1e-9, line: line)
            XCTAssertEqual(print.maxY, Double(frame.maxY), accuracy: 1e-9, line: line)
            XCTAssertGreaterThanOrEqual(print.minU, 0, line: line)
        }
        same(leaf.front, spine: leaf.spineStart, turned: false, low)
        same(leaf.covered, spine: leaf.spineStart, turned: true, low)
        same(leaf.back, spine: leaf.spineEnd, turned: true, high)
        same(leaf.revealed, spine: leaf.spineEnd, turned: false, high)
        // Read from the left: on the side the sheets leave in a manga, the
        // spine is at the page's right.
        XCTAssertEqual(leaf.front.leftAtSpine, direction == .leftToRight, line: line)
        XCTAssertEqual(leaf.revealed?.leftAtSpine ?? (direction == .leftToRight),
                       direction == .leftToRight, line: line)
        XCTAssertEqual(leaf.back?.leftAtSpine ?? (direction == .rightToLeft),
                       direction == .rightToLeft, line: line)
    }

    // MARK: - Pages of different sizes

    private func leaf(turned: Double) -> CurlLeaf {
        var book = CurlBook(count: 9, at: 0)
        _ = book.grab(forward: true, hold: 0.5)
        book.drag(turned: turned, hold: 0.5, lean: 0)
        return book.leaves[0]
    }

    func testSheetGoesFromTheSizeOfItsFrontToThatOfItsBack() throws {
        // The cover alone fills the height; two pages side by side do not.
        let cover = spread([1], ratio: 0.8), inner = spread([2, 3], ratio: 0.8)
        let layout = try layout(cover, inner)
        let before = layout.pose(of: leaf(turned: 0)), after = layout.pose(of: leaf(turned: 1))
        XCTAssertEqual(before.top, Double(cover.frames[0].minY))
        XCTAssertEqual(before.sheet.height, Double(cover.frames[0].height))
        XCTAssertEqual(before.sheet.width - before.sheet.margin, Double(cover.frames[0].width),
                       accuracy: 1e-9)
        XCTAssertEqual(after.top, Double(inner.frames[0].minY))
        XCTAssertEqual(after.sheet.height, Double(inner.frames[0].height))
        XCTAssertEqual(after.sheet.width - after.sheet.margin, Double(inner.frames[0].width),
                       accuracy: 1e-9)
        XCTAssertLessThan(after.sheet.height, before.sheet.height - 50)
        let half = layout.pose(of: leaf(turned: 0.5))
        XCTAssertEqual(half.sheet.height, (before.sheet.height + after.sheet.height) / 2, accuracy: 1e-9)
    }

    func testPageUnderTheSheetShowsNoMoreThanTheSheetHid() throws {
        // A wide page (a double page scanned as one) before a tall one.
        let phone = CGSize(width: 400, height: 860)
        let wide = spread([7], ratio: 1.4, in: phone), tall = spread([8], ratio: 0.7, in: phone)
        let on = try layout(wide, tall, width: 400)
        XCTAssertEqual(on.revealed(at: 0)?.minY, on.front.minY)
        XCTAssertEqual(on.revealed(at: 0)?.maxY, on.front.maxY)
        XCTAssertEqual(on.revealed(at: 1), on.revealed)
        // In full before a second tap can lift it.
        var book = CurlBook(count: 9, at: 0)
        book.turn(to: 1, hold: 0.5)
        for _ in 0..<12 { _ = book.step(1.0 / 120) }
        XCTAssertEqual(on.revealed(at: book.leaves[0].travel), on.revealed)
        // A smaller page under a larger one is hidden anyway.
        let back = try layout(tall, wide, width: 400)
        XCTAssertEqual(back.revealed(at: 0), back.revealed)
        XCTAssertEqual(back.revealed(at: 1), back.revealed)

        // The page a sheet lands on is gone from around it when it is down.
        let large = spread([2, 3], ratio: 0.71), small = spread([4, 5], ratio: 0.8)
        let bound = try layout(large, small)
        XCTAssertEqual(bound.covered(at: 0), bound.covered)
        let end = try XCTUnwrap(bound.covered(at: 1)), under = try XCTUnwrap(bound.back)
        XCTAssertGreaterThanOrEqual(end.minY, under.minY - 1e-9)
        XCTAssertLessThanOrEqual(end.maxY, under.maxY + 1e-9)
        XCTAssertLessThanOrEqual(end.maxU, under.maxU + 1e-9)
    }

    func testNothingToTurnWithoutPages() {
        XCTAssertNil(LeafLayout(from: .init(pages: [], frames: []), to: spread([1]),
                                direction: .rightToLeft, screenWidth: 1000, gap: 1))
        XCTAssertNil(LeafLayout(from: spread([1]), to: .init(pages: [2], frames: []),
                                direction: .rightToLeft, screenWidth: 1000, gap: 1))
    }

    // MARK: - Spine

    func testSpineShiftsWithTheSheetsInTheAir() throws {
        let cover = try layout(spread([1]), spread([2, 3]))
        let inner = try layout(spread([2, 3]), spread([4, 5]))
        var book = CurlBook(count: 9, at: 0)
        XCTAssertNotNil(book.grab(forward: true, hold: 0.5))
        for (turned, x) in [(0.0, cover.spineStart), (1, cover.spineEnd),
                            (0.5, (cover.spineStart + cover.spineEnd) / 2)] {
            book.drag(turned: turned, hold: 0.5, lean: 0)
            XCTAssertEqual(LeafLayout.spine(of: [(cover, book.leaves[0])]), x, accuracy: 1e-9)
        }
        // The next sheet in the air as well: it starts where the first ends.
        book.drag(turned: 1, hold: 0.5, lean: 0)
        book.release(commit: 1, speed: 0)
        XCTAssertNotNil(book.grab(forward: true, hold: 0.5))
        let run = zip([cover, inner], book.leaves).map { (layout: $0, leaf: $1) }
        XCTAssertEqual(LeafLayout.spine(of: run), inner.spineStart, accuracy: 1e-9)
        XCTAssertEqual(LeafLayout.spine(of: []), 0)
    }

    func testFingerHoldsTheEdgeWhileTheBookShifts() throws {
        // Opening the cover, the spine moves under the sheet and the sheet
        // gets smaller; its edge still is where the finger is.
        let cover = try layout(spread([1], ratio: 0.8), spread([2, 3], ratio: 0.8))
        let path = cover.path
        XCTAssertNotEqual(path.widening, 0)
        let grab = CurlGrab(finger: path.start, turned: 0, path: path)
        for x in stride(from: path.start, through: path.end, by: 20) {
            let leaf = leaf(turned: grab.turned(finger: x))
            let pose = cover.pose(of: leaf)
            let spine = LeafLayout.spine(of: [(cover, leaf)])
            XCTAssertEqual(spine - leaf.edge * pose.sheet.width, x, accuracy: 1e-6)
        }
    }
}
