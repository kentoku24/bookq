import XCTest
@testable import BookqCore

/// The rules of a page read downwards: which pages, how wide, where a tap
/// stops, and what survives a change of screen.
final class LongStripTests: XCTestCase {
    private let phone = CGSize(width: 402, height: 874)
    private let phoneOnItsSide = CGSize(width: 874, height: 402)
    /// 400 x 6000 pixels.
    private let ratio: CGFloat = 400 / 6000

    private func strip(cuts: [Double] = []) -> LongStrip {
        LongStrip(aspectRatio: ratio, screen: phone, cuts: cuts)
    }

    func testWhatCountsAsALongStrip() {
        XCTAssertTrue(LongStrip.isLongStrip(width: 400, height: 1000))
        XCTAssertFalse(LongStrip.isLongStrip(width: 401, height: 1000))
        XCTAssertTrue(LongStrip.isLongStrip(width: 400, height: 6000))
        XCTAssertFalse(LongStrip.isLongStrip(width: 80, height: 120))
        XCTAssertFalse(LongStrip.isLongStrip(width: 0, height: 0))
        XCTAssertFalse(LongStrip.isLongStrip(width: 0, height: 1000))
        XCTAssertFalse(LongStrip.isLongStrip(aspectRatio: nil))

        // The same verdict whichever way the size reached the app.
        for width in 390...410 {
            XCTAssertEqual(LongStrip.isLongStrip(aspectRatio: CGFloat(width) / 1000),
                           width <= 400, "\(width)")
            XCTAssertEqual(PageFacts(name: "p", width: width, height: 1000).isLongStrip,
                           width <= 400, "\(width)")
        }
        XCTAssertFalse(PageFacts(name: "not measured").isLongStrip)
    }

    func testDisplayWidth() {
        let widths: [(CGSize, CGFloat)] = [
            (phone, 402), (phoneOnItsSide, 480),
            (CGSize(width: 820, height: 1180), 820), (CGSize(width: 1180, height: 820), 738),
            (CGSize(width: 1920, height: 1080), 972),
        ]
        for (screen, width) in widths {
            XCTAssertEqual(LongStrip.displayWidth(in: screen), width, accuracy: 0.001, "\(screen)")
            XCTAssertEqual(LongStrip(aspectRatio: ratio, screen: screen).width, width,
                           accuracy: 0.001, "\(screen)")
        }
        XCTAssertEqual(strip().height, 6030, accuracy: 0.001)
        XCTAssertEqual(LongStrip(aspectRatio: ratio, screen: phoneOnItsSide).height, 7200,
                       accuracy: 0.001)
    }

    func testStepsEndAtTheCuts() {
        let byWindow: [CGFloat] = [0, 743, 1486, 2229, 2972, 3715, 4457, 5156]
        XCTAssertEqual(strip().stops, byWindow)

        let cuts = (0..<10).map { Double(580 + $0 * 600) / 6000 }
        XCTAssertEqual(strip(cuts: cuts).stops,
                       [0, 447, 1050, 1653, 2256, 2859, 3462, 4065, 4668, 5156])

        // Too close to the start of the row to be worth a step.
        XCTAssertEqual(strip(cuts: [0.02]).stops, byWindow)

        let nearlyWhole = LongStrip(width: 340, height: 890, screenHeight: 874)
        XCTAssertEqual(nearlyWhole.stops, [8])
        XCTAssertNil(nearlyWhole.stop(after: 8))
        XCTAssertNil(nearlyWhole.stop(before: 8))

        // Seen whole (a narrow window beside another app): nothing to step.
        let whole = LongStrip(aspectRatio: 0.4, screen: CGSize(width: 320, height: 1024))
        XCTAssertEqual(whole.stops, [0])
        XCTAssertEqual(whole.maxOffset, 0)
        XCTAssertNil(whole.stop(after: 0))
    }

    func testTheNextStepIsCountedFromWhatIsSeen() {
        let strip = strip()
        XCTAssertEqual(strip.stop(after: 0), 743)
        XCTAssertEqual(strip.stop(after: 700), 1486)
        XCTAssertEqual(strip.stop(after: 5100), 5156)
        XCTAssertNil(strip.stop(after: 5155))

        XCTAssertEqual(strip.stop(before: 5156), 4457)
        XCTAssertEqual(strip.stop(before: 60), 0)
        XCTAssertNil(strip.stop(before: 2))
    }

    func testDepthSurvivesARotation() {
        let upright = strip()
        let wide = LongStrip(aspectRatio: ratio, screen: phoneOnItsSide)
        let depth = upright.depth(atOffset: 3015)
        XCTAssertEqual(depth, 0.5, accuracy: 1e-9)
        XCTAssertEqual(wide.offset(atDepth: depth), 3600, accuracy: 0.001)
        XCTAssertEqual(upright.offset(atDepth: wide.depth(atOffset: 3600)), 3015, accuracy: 0.001)
        XCTAssertEqual(wide.offset(atDepth: 0.95), 6798, accuracy: 0.001)
        XCTAssertEqual(wide.offset(atDepth: -0.1), 0)
    }

    /// What is on screen is always held, and never five screens in all.
    func testPiecesCoverTheScreenAndNoMoreThanFiveScreens() {
        for ratio in [0.4, 400.0 / 6000, 1600.0 / 20000, 0.013] as [CGFloat] {
            for screen in [phone, phoneOnItsSide] {
                let strip = LongStrip(aspectRatio: ratio, screen: screen)
                let piece = strip.height / CGFloat(strip.pieceCount)
                XCTAssertLessThanOrEqual(piece, screen.height)
                for y in stride(from: 0, through: strip.maxOffset, by: 7) {
                    let seen = strip.piecesSeen(at: y), kept = strip.piecesKept(at: y)
                    XCTAssertLessThanOrEqual(CGFloat(seen.lowerBound) * piece, y)
                    XCTAssertGreaterThanOrEqual(CGFloat(seen.upperBound) * piece,
                                                min(y + screen.height, strip.height) - 0.001)
                    XCTAssertTrue(kept.contains(seen.lowerBound))
                    XCTAssertTrue(kept.contains(seen.upperBound - 1))
                    XCTAssertLessThanOrEqual(kept.count, 5)
                    XCTAssertLessThanOrEqual(CGFloat(kept.count + 1) * piece, screen.height * 5,
                                             "no room to print one of them on another paper")
                }
            }
        }
        XCTAssertEqual(strip().pieceCount, 7)
        XCTAssertEqual(strip().piecesKept(at: 0), 0..<3)
        XCTAssertEqual(strip().piecesSeen(at: 5156), 5..<7)
    }

    /// Everything that comes by is there, with what is held already and stays;
    /// never five screens in all, however far it goes.
    func testPiecesOfASlide() {
        XCTAssertEqual(strip().pieces(slidingFrom: 743, to: 1486) { _ in false }, 0..<3)
        XCTAssertEqual(strip().pieces(slidingFrom: 1486, to: 743) { _ in false }, 0..<3)
        XCTAssertEqual(strip().pieces(slidingFrom: 0, to: 447) { _ in false }, 0..<2)
        XCTAssertEqual(strip().pieces(slidingFrom: 0, to: 447) { $0 < 3 }, 0..<3)
        XCTAssertEqual(strip().pieces(slidingFrom: 0, to: 447) { _ in true }, 0..<3,
                       "held, but not to be kept there")
        XCTAssertEqual(strip().pieces(slidingFrom: 0, to: 5156) { _ in true }, 2..<7)
        XCTAssertEqual(strip().pieces(slidingFrom: 5156, to: 0) { _ in true }, 0..<5)

        for ratio in [0.4, 400.0 / 6000, 1600.0 / 20000, 0.013] as [CGFloat] {
            for screen in [phone, phoneOnItsSide] {
                let strip = LongStrip(aspectRatio: ratio, screen: screen)
                let piece = strip.height / CGFloat(strip.pieceCount)
                for y in stride(from: 0, through: strip.maxOffset, by: 97) {
                    for step in [-3, -0.85, -0.3, 0.3, 0.85, 3] as [CGFloat] {
                        let target = min(max(y + step * screen.height, 0), strip.maxOffset)
                        let there = strip.pieces(slidingFrom: y, to: target) { _ in true }
                        XCTAssertLessThanOrEqual(CGFloat(there.count) * piece, screen.height * 5)
                        XCTAssertEqual(strip.piecesSeen(at: target).clamped(to: there),
                                       strip.piecesSeen(at: target), "\(y) → \(target)")
                    }
                }
            }
        }
    }

    /// Both screens have to have shown a panel before a tap leaves it.
    func testTheScreenThatShowsLessSetsTheWindow() {
        let monitor = CGSize(width: 1920, height: 1080)
        let shared = LongStrip(aspectRatio: ratio, screen: phone, otherScreen: monitor)
        XCTAssertEqual(shared.window, 446.7, accuracy: 0.05)
        XCTAssertEqual(Array(shared.stops.prefix(3)), [0, 380, 759])
        // On its side the phone is the one that shows less.
        let wide = LongStrip(aspectRatio: ratio, screen: phoneOnItsSide, otherScreen: monitor)
        XCTAssertEqual(wide.window, 402, accuracy: 0.001)
    }
}

/// Spreads around a long strip.
final class LongStripSpreadTests: XCTestCase {
    private func work(_ counts: [Int]) -> ReaderWork {
        let chapters = counts.enumerated().map { c, count in
            ReaderChapter(name: "\(c)", fullPath: "w/\(c)",
                          images: (0..<count).map { PageRef(name: "\($0)", folder: "w/\(c)") })
        }
        return ReaderWork.assemble(clickedPath: "w/0", chapters: chapters,
                                   pageMode: .spread)
    }

    func testALongStripStandsAlone() {
        let eight = work([8])
        let one = eight.regrouped(longStrips: [2])
        XCTAssertEqual(one.spreads, [[0, 1], [2], [3, 4], [5, 6], [7]])
        XCTAssertEqual(one.longStrip(inSpread: 1), 2)
        XCTAssertNil(one.longStrip(inSpread: 0))
        var cover = PairEvidence()
        cover.learn(from: BookFacts(path: "w/0", pages: []), chapter: 0, of: eight)
        XCTAssertEqual(cover.covers, [0])
        XCTAssertEqual(eight.regrouped(longStrips: [2], evidence: cover).spreads,
                       [[0], [1], [2], [3, 4], [5, 6], [7]])
        XCTAssertEqual(eight.regrouped(longStrips: [1, 2]).spreads,
                       [[0], [1], [2], [3, 4], [5, 6], [7]])

        // A strip shifts the parity the spacer before chapter 2 was put in
        // for: neither it nor the pages may pair across the chapters.
        let two = work([3, 4])
        XCTAssertEqual(two.boundaries, [0, 4])
        XCTAssertEqual(two.regrouped(longStrips: [0]).spreads,
                       [[0], [1, 2], [4, 5], [6, 7]])
        XCTAssertEqual(work([4, 4]).regrouped(longStrips: [0]).spreads,
                       [[0], [1, 2], [3], [4, 5], [6, 7]])

        // The grouping survives a change of layout, and goes with the strips.
        XCTAssertEqual(one.withMode(.single).withMode(.spread).spreads,
                       one.spreads)
        XCTAssertEqual(one.regrouped(longStrips: []), eight)
    }
}
