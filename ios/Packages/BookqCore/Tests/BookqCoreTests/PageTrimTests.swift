import XCTest
@testable import BookqCore

/// `PageTrim`: how much margin a volume's pages lose. `SpreadPlacement`:
/// where they lie then, and which part of them is shown.
final class PageTrimTests: XCTestCase {
    private let usual = PageMargins(left: 0.08, top: 0.06, right: 0.08, bottom: 0.06)

    private func facts(_ trims: [PageMargins], complete: Bool = true) -> BookFacts {
        BookFacts(path: "Series/vol1", complete: complete, pages: trims.enumerated().map {
            PageFacts(name: "\($0.offset).jpg", width: 1000, height: 1500, trim: $0.element)
        })
    }

    /// Ten pages of 1000×1500, all with the same margins.
    private var volume: PageTrim {
        PageTrim(facts: facts(Array(repeating: usual, count: 10)))
    }

    private func source(_ margins: PageMargins? = nil, _ trim: PageTrim? = nil,
                        aspectRatio: CGFloat = 1000.0 / 1500) -> SpreadPlacement.Source {
        .init(aspectRatio: aspectRatio, cut: (trim ?? volume).cut(margins ?? usual))
    }

    private func single(_ source: SpreadPlacement.Source, in screen: CGSize,
                        gap: CGFloat = 0.5, amongPairs: Bool = false) -> SpreadPlacement {
        SpreadPlacement([source], direction: .rightToLeft, gap: gap, in: screen,
                        amongPairs: amongPairs)
    }

    private func check(_ margins: PageMargins?, _ left: Double, _ top: Double, _ right: Double,
                       _ bottom: Double, line: UInt = #line) {
        guard let margins else { return XCTFail("nothing is cut", line: line) }
        XCTAssertEqual(margins.left, left, accuracy: 1e-9, "left", line: line)
        XCTAssertEqual(margins.top, top, accuracy: 1e-9, "top", line: line)
        XCTAssertEqual(margins.right, right, accuracy: 1e-9, "right", line: line)
        XCTAssertEqual(margins.bottom, bottom, accuracy: 1e-9, "bottom", line: line)
    }

    private func check(_ size: CGSize, _ width: CGFloat, _ height: CGFloat,
                       accuracy: CGFloat = 0.01, line: UInt = #line) {
        XCTAssertEqual(size.width, width, accuracy: accuracy, "width", line: line)
        XCTAssertEqual(size.height, height, accuracy: accuracy, "height", line: line)
    }

    private func check(_ crop: PageCrop, x: Double, _ width: Double, y: Double, _ height: Double,
                       line: UInt = #line) {
        XCTAssertEqual(crop.x, x, accuracy: 1e-9, "x", line: line)
        XCTAssertEqual(crop.width, width, accuracy: 1e-9, "width", line: line)
        XCTAssertEqual(crop.y, y, accuracy: 1e-9, "y", line: line)
        XCTAssertEqual(crop.height, height, accuracy: 1e-9, "height", line: line)
    }

    // MARK: - How much is cut

    func testLimitIsTakenFromTheWholeVolume() {
        check(volume.limit, 0.085, 0.065, 0.085, 0.065)

        var narrow = usual
        narrow.left = 0.03
        func mixed(narrow count: Int) -> PageMargins? {
            PageTrim(facts: facts(Array(repeating: narrow, count: count)
                + Array(repeating: usual, count: 10 - count))).limit
        }
        check(mixed(narrow: 2), 0.085, 0.065, 0.085, 0.065)
        check(mixed(narrow: 3), 0.035, 0.065, 0.085, 0.065)
        // Half a percent is no margin, and says nothing about the others.
        narrow.left = 0.005
        check(mixed(narrow: 3), 0.085, 0.065, 0.085, 0.065)

        let wide = PageMargins(left: 0.3, top: 0.3, right: 0.3, bottom: 0.3)
        check(PageTrim(facts: facts(Array(repeating: wide, count: 10))).limit,
              0.12, 0.12, 0.12, 0.12)
    }

    func testRareMarginsAreNotCut() {
        let left = PageMargins(left: 0.08, top: 0, right: 0, bottom: 0)
        func limit(pagesWithMargin count: Int) -> PageMargins? {
            PageTrim(facts: facts(Array(repeating: left, count: count)
                + Array(repeating: .none, count: 10 - count))).limit
        }
        check(limit(pagesWithMargin: 2), 0, 0, 0, 0)
        check(limit(pagesWithMargin: 3), 0.085, 0, 0, 0)
    }

    func testSidesDrawnToTheEdgeStay() {
        check(volume.cut(PageMargins(left: 0, top: 0.06, right: 0.08, bottom: 0.06)),
              0, 0.048, 0.068, 0.048)
        check(volume.cut(PageMargins(left: 0.012, top: 0.012, right: 0.012, bottom: 0.012)),
              0, 0, 0, 0)
    }

    // MARK: - One page

    func testASinglePageGrowsByItsMargins() {
        // The sides go; above and below there is room for the paper.
        let upright = single(source(), in: CGSize(width: 390, height: 844))
        check(upright.size, 390, 677.08)
        check(upright.pages[0].frame.size, 390, 677.08)
        check(upright.pages[0].crop, x: 0.068, 0.864, y: 0, 1)

        let wide = single(source(), in: CGSize(width: 844, height: 390))
        XCTAssertEqual(wide.size.height, 390, accuracy: 0.01)
        check(wide.pages[0].crop, x: 0, 1, y: 0.048, 0.904)

        // To the pixel, as the picture is asked for.
        check(upright.aligned(toScale: 3).pages[0].frame.size, 1170.0 / 3, 2031.0 / 3,
              accuracy: 1e-9)

        // A long strip on 402×874: as wide as that screen reads it.
        let strip = SpreadPlacement.longStrip(source(aspectRatio: 400.0 / 6000), width: 402)
        check(strip.frame.size, 402, 6309.2, accuracy: 0.05)
        check(strip.crop, x: 0.068, 0.864, y: 0.048, 0.904)
        XCTAssertEqual(strip.crop.heightShown(ofPage: 0.3), 0.2788, accuracy: 0.0001)
        XCTAssertEqual(strip.crop.heightOnPage(ofShown: 0.25), 0.274, accuracy: 1e-9)

        // Read down in steps, by the gutters and beside a monitor that shows
        // the margins: the monitor sees the 1080 / 14580 of the whole page.
        let screen = CGSize(width: 402, height: 874)
        let cut = volume.cut(usual)
        let alone = LongStrip(aspectRatio: 400.0 / 6000, screen: screen, cuts: [0.01, 0.12, 0.99],
                              cut: cut)
        XCTAssertEqual(alone.crop, strip.crop)
        XCTAssertEqual(alone.height, strip.frame.height)
        XCTAssertEqual(alone.window, 874)
        // The row down to 0.12 of the page, 502.5 pt of what is left of it.
        XCTAssertEqual(alone.stops.first, 0)
        XCTAssertEqual(try XCTUnwrap(alone.stop(after: 0)), 503, accuracy: 1)
        let followed = LongStrip(aspectRatio: 400.0 / 6000, screen: screen,
                                 otherScreen: CGSize(width: 1920, height: 1080), cut: cut)
        XCTAssertEqual(followed.window, 517.0, accuracy: 0.05)
        XCTAssertEqual(Array(followed.stops.prefix(3)), [0, 439, 879])
    }

    /// A picture that shows more of a page than its frame, or less, belongs
    /// where the page has that part.
    func testAPictureOfAnotherPartLiesWhereItBelongs() {
        let sides = PageCrop(x: 0.068, y: 0, width: 0.864, height: 1)
        let level = PageCrop(x: 0, y: 0.048, width: 1, height: 0.904)
        let frame = CGRect(x: 0, y: 0, width: 432, height: 750)
        let page = sides.place(of: .whole, in: frame)
        XCTAssertEqual(page.minX, -34, accuracy: 1e-9)
        XCTAssertEqual(page.minY, 0, accuracy: 1e-9)
        check(page.size, 500, 750)
        let part = sides.place(of: level, in: frame)
        XCTAssertEqual(part.minX, -34, accuracy: 1e-9)
        XCTAssertEqual(part.minY, 36, accuracy: 1e-9)
        check(part.size, 500, 678)
        XCTAssertEqual(sides.place(of: sides, in: frame), frame)
        XCTAssertEqual(PageCrop.whole.place(of: .whole, in: frame), frame)

        XCTAssertTrue(PageCrop.whole.contains(sides) && sides.contains(sides))
        XCTAssertFalse(sides.contains(.whole) || sides.contains(level) || level.contains(sides))
    }

    func testPagesPastTheLimitShareOneScale() {
        func all(_ margin: Double) -> SpreadPlacement.Source {
            source(PageMargins(left: margin, top: margin, right: margin, bottom: margin))
        }
        for screen in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
            let some = single(all(0.1), in: screen), lots = single(all(0.3), in: screen)
            XCTAssertEqual(some, lots)
            XCTAssertNotEqual(some.pages[0].crop, .whole)
        }
    }

    // MARK: - Two pages

    func testAPairKeepsItsGutterAndItsLevel() throws {
        let tablet = CGSize(width: 1366, height: 1024)
        let shallow = source(PageMargins(left: 0.08, top: 0.06, right: 0.03, bottom: 0.02))
        let pair = SpreadPlacement([source(), shallow], direction: .rightToLeft, gap: 0.5,
                                   in: tablet)
        let right = pair.pages[0], left = pair.pages[1]
        for page in pair.pages {
            check(page.frame.size, 682.75, 1024)
            XCTAssertEqual(page.frame.minY, 0)
            XCTAssertEqual(page.crop.y, 0.048, accuracy: 1e-9)
            XCTAssertEqual(page.crop.height, 0.944, accuracy: 1e-9)
        }
        XCTAssertEqual(right.crop.x, 0)
        XCTAssertEqual(left.crop.x + left.crop.width, 1, accuracy: 1e-9)
        XCTAssertEqual(left.frame.minX, 0)
        XCTAssertEqual(right.frame.minX - left.frame.maxX, 0.5, accuracy: 1e-9)
        check(pair.size, 1366, 1024)

        // Whichever of the two has less to give.
        let high = source(PageMargins(left: 0.08, top: 0.02, right: 0.08, bottom: 0.06))
        for page in SpreadPlacement([high, source()], direction: .rightToLeft, gap: 0.5,
                                    in: tablet).pages {
            XCTAssertEqual(page.crop.y, 0.008, accuracy: 1e-9)
            XCTAssertEqual(page.crop.height, 0.944, accuracy: 1e-9)
        }

        // Read from left to right the first page is the left one.
        let western = SpreadPlacement([shallow, source()], direction: .leftToRight, gap: 0.5,
                                      in: tablet)
        XCTAssertEqual(western.pages, [left, right])

        // The smaller margin of the two outer sides goes on both.
        let narrow = source(PageMargins(left: 0.03, top: 0.06, right: 0.08, bottom: 0.06))
        let even = SpreadPlacement([source(), narrow], direction: .rightToLeft, gap: 0,
                                   in: CGSize(width: 1000, height: 1024))
        for page in even.pages {
            XCTAssertEqual(page.crop.width, 0.982, accuracy: 1e-9)
            check(page.frame.size, 500, 763.75)
        }

        // Two halves of a pixel do not make the pair wider than the screen.
        let pixels = pair.aligned(toScale: 2)
        XCTAssertEqual(pixels.pages.map { $0.frame.width * 2 }, [1365, 1366])
        XCTAssertEqual(pixels.pages[0].frame.maxX, 1366)
    }

    /// Height on screen of a whole page.
    private func scale(of page: SpreadPlacement.Page) -> Double {
        page.frame.height / page.crop.height
    }

    func testALonePageAmongPairsKeepsTheirScale() {
        let tablet = CGSize(width: 1366, height: 1024)
        let pair = SpreadPlacement([source(), source()], direction: .rightToLeft, gap: 0,
                                   in: tablet)
        let paired = scale(of: pair.pages[0])
        let lone = single(source(), in: tablet, gap: 0, amongPairs: true)
        XCTAssertEqual(scale(of: lone.pages[0]) / paired, 1, accuracy: 0.001)
        let elsewhere = single(source(), in: tablet, gap: 0)
        XCTAssertEqual(scale(of: elsewhere.pages[0]) / paired, 1.03, accuracy: 0.005)

        // Where a pair is much smaller, a lone page uses the screen; and a
        // drawing across two pages is as wide as a pair already.
        let square = CGSize(width: 1000, height: 1024)
        XCTAssertEqual(single(source(), in: square, gap: 0, amongPairs: true),
                       single(source(), in: square, gap: 0))
        let double = source(aspectRatio: 1.2), phone = CGSize(width: 844, height: 390)
        XCTAssertEqual(single(double, in: phone, gap: 0, amongPairs: true),
                       single(double, in: phone, gap: 0))
    }

    // MARK: - Nothing cut

    func testNoTrimIsTodaysLayout() {
        let ratios: [CGFloat] = [0.667, 2.0, 0.45]
        let spreads = ratios.map { [$0] } + ratios.flatMap { a in ratios.map { [a, $0] } }
        for screen in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
            for spread in spreads {
                for direction in ReadingDirection.allCases {
                    let placed = SpreadPlacement(
                        spread.map { source(nil, .off, aspectRatio: $0) },
                        direction: direction, gap: 0.5, in: screen)
                    let today = ReaderWork.spreadFit(ars: spread, gap: 0.5, in: screen)
                    check(placed.size, today.width, today.height, accuracy: 1e-6)
                    for (page, ratio) in zip(placed.pages, spread) {
                        check(page.frame.size, ratio * today.height, today.height, accuracy: 1e-6)
                        XCTAssertEqual(page.crop, .whole)
                    }
                }
            }
        }

        // Not even the scale of the pairs around it.
        let tablet = CGSize(width: 1366, height: 1024)
        let untouched = source(nil, .off, aspectRatio: 0.75)
        XCTAssertEqual(single(untouched, in: tablet, gap: 0, amongPairs: true).size.height, 1024)
        let bare = source(PageMargins.none, aspectRatio: 0.75)
        XCTAssertEqual(single(bare, in: tablet, gap: 0, amongPairs: true).size.height, 910.7,
                       accuracy: 0.05)

        // Switched off, nothing known, or not all of it yet.
        let margins = Array(repeating: usual, count: 10)
        XCTAssertNil(PageTrim(facts: facts(margins), isOn: false).cut(usual))
        XCTAssertNil(PageTrim(facts: nil).cut(usual))
        XCTAssertNil(PageTrim(facts: facts(margins, complete: false)).cut(usual))
    }
}
