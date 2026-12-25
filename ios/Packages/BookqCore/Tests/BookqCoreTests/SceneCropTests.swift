import XCTest
@testable import BookqCore

/// `SceneCrop`: which strip of a page a 続きを読む card shows.
final class SceneCropTests: XCTestCase {
    private static let margins = PageMargins(left: 0.05, top: 0.05, right: 0.05, bottom: 0.05)

    /// 1000×1500 with a margin of 0.05 all around.
    private func page(cuts: [Double] = [0.35, 0.65], opensBook: Bool = false) -> SceneCrop {
        SceneCrop(pageWidth: 1000, pageHeight: 1500, trim: Self.margins, cuts: cuts,
                  opensBook: opensBook)
    }

    private func assertRect(_ rect: CGRect, _ x: Double, _ y: Double, _ width: Double,
                            _ height: Double, file: StaticString = #filePath, line: UInt = #line) {
        for (got, wanted) in [(rect.minX, x), (rect.minY, y), (rect.width, width), (rect.height, height)] {
            XCTAssertEqual(Double(got), wanted, accuracy: 0.0001, "\(rect)", file: file, line: line)
        }
    }

    private func assertTops(_ crop: SceneCrop, _ wanted: [Double],
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(crop.tops.count, wanted.count, "\(crop.tops)", file: file, line: line)
        for (got, wanted) in zip(crop.tops, wanted) {
            XCTAssertEqual(got, wanted, accuracy: 0.0001, file: file, line: line)
        }
    }

    /// Rows with `amount` of change from row `from` on and `before` above it.
    private func rows(_ before: Double, from: Int, _ amount: Double, of count: Int = 180) -> [Double] {
        (0..<count).map { $0 < from ? before : amount }
    }

    func testTheFirstTierIsShown() {
        assertRect(page().rect(), 0.05, 0.03125, 0.9, 0.3375)
        // 0.1 is only 0.05 below the margin: not a tier of its own.
        assertRect(page(cuts: [0.1, 0.35, 0.65]).rect(), 0.05, 0.03125, 0.9, 0.3375)
    }

    func testPagesWithFewTiersAreCutEvenly() {
        assertTops(SceneCrop(pageWidth: 1000, pageHeight: 1500), [0, 0.375, 0.625])
        assertTops(SceneCrop(pageWidth: 1000, pageHeight: 1500, cuts: [0.6]), [0, 0.6])
        // The foot of the drawing, 0.95, is too close to 0.9 for one more.
        assertTops(page(cuts: [0.35, 0.9]), [0.03125, 0.35])
    }

    func testOnlyAMuchLivelierTierWins() {
        XCTAssertEqual(page().rect(change: rows(10, from: 113, 13)).minY, 0.03125, accuracy: 0.0001)
        XCTAssertEqual(page().rect(change: rows(10, from: 113, 14)).minY, 0.63125, accuracy: 0.0001)
        XCTAssertEqual(page().rect(change: rows(10, from: 0, 10)).minY, 0.03125, accuracy: 0.0001)
        // The second and the third tier have the same: the upper one.
        XCTAssertEqual(page().rect(change: rows(0, from: 59, 20)).minY, 0.33125, accuracy: 0.0001)
    }

    func testTheCoverIsCutAboveItsMiddle() {
        let lively = rows(10, from: 113, 1000)
        XCTAssertEqual(page().rect(change: lively).minY, 0.63125, accuracy: 0.0001,
                       "the third tier wins on any other page")
        assertRect(page(opensBook: true).rect(change: lively), 0.05, 0.1855, 0.9, 0.3375)
    }

    func testTheRangeStaysInsideThePage() {
        assertRect(SceneCrop(pageWidth: 2000, pageHeight: 1000).rect(), 0.0556, 0, 0.8889, 1)
        let blank = SceneCrop(pageWidth: 1000, pageHeight: 1500,
                              trim: PageMargins(left: 0.45, top: 0.4, right: 0.45, bottom: 0.4))
        XCTAssertEqual(blank.rect().minX, 0, accuracy: 0.0001)
        XCTAssertEqual(blank.rect().width, 1, accuracy: 0.0001)

        let sides = [0, 0.05, 0.3, 0.5]
        let someCuts = [[], [0.5], [0.2, 0.8], [0.1, 0.4, 0.95], [0.25, 0.5, 0.75, 0.9],
                        [0.15, 0.3, 0.45, 0.6, 0.99]]
        let shapes = [0.05, 0.1, 0.25, 0.5, 0.6667, 1, 1.5, 16.0 / 9, 2, 3]
        let foot = rows(0, from: 150, 50)
        var checked = 0
        for l in sides { for t in sides { for r in sides { for b in sides {
            let trim = PageMargins(left: l, top: t, right: r, bottom: b)
            for cuts in someCuts { for shape in shapes { for opensBook in [false, true] {
                // Both the whole page and what `/thumb` shows of it.
                for visible in Set([1, min(1, 4 * shape)]) {
                    let crop = SceneCrop(pageWidth: 1200 * shape, pageHeight: 1200, trim: trim,
                                         cuts: cuts, opensBook: opensBook, visible: visible)
                    for change in [[], foot] {
                        let rect = crop.rect(change: change)
                        let ratio = Double(rect.width) * shape / Double(rect.height)
                        guard rect.minX >= 0, rect.minY >= 0, rect.maxX <= 1 + 1e-9,
                              rect.maxY <= visible + 1e-9,
                              abs(ratio * 9 / 16 - 1) < 0.001 else {
                            return XCTFail("\(rect) for \(trim), \(cuts), \(shape), \(visible)")
                        }
                        checked += 1
                    }
                }
            } } }
        } } } }
        XCTAssertGreaterThan(checked, 4 * 4 * 4 * 4 * 6 * 10 * 2 * 2)
    }

    func testACutOffThumbnailLimitsTheTiers() {
        func strip(cuts: [Double] = [0.2, 0.5, 0.8], top: Double = 0,
                   opensBook: Bool = false) -> SceneCrop {
            SceneCrop(pageWidth: 240, pageHeight: 2400,
                      trim: PageMargins(left: 0, top: top, right: 0, bottom: 0),
                      cuts: cuts, opensBook: opensBook, visible: 0.4)
        }
        // The rows span what the picture shows: 0.2 of the page is halfway.
        let second = rows(1, from: 240, 10, of: 480)
        let cases: [(crop: SceneCrop, change: [Double], y: Double)] = [
            (strip(), second, 0.2),
            (strip(), [], 0),
            (strip(opensBook: true), second, 0.09625),
            (strip(cuts: [], top: 0.5), second, 0),
        ]
        for (i, one) in cases.enumerated() {
            let rect = one.crop.rect(change: one.change)
            XCTAssertEqual(rect.minY, one.y, accuracy: 0.0001, "case \(i)")
            XCTAssertLessThanOrEqual(rect.maxY, 0.4 + 1e-9, "case \(i)")
        }
    }
}
