import XCTest
@testable import BookqCore

/// Pins the reader-engine math of spec 2026-12-15 §4: strip geometry,
/// tap intent, decode sizing, prefetch order and chapter jumps.
final class ReaderLayoutTests: XCTestCase {

    private func pages(_ folder: String, _ names: [String]) -> [PageRef] {
        names.map { PageRef(name: $0, folder: folder) }
    }

    private func chapter(_ name: String, _ path: String, _ n: Int) -> ReaderChapter {
        ReaderChapter(name: name, fullPath: path,
                      images: n > 0 ? pages(path, (1...n).map { "p\($0).png" }) : [])
    }

    private func book(_ n: Int, mode: ReaderPageMode, offset: Int = 0) -> ReaderWork {
        ReaderWork.assemble(clickedPath: "a", chapters: [chapter("a", "a", n)],
                            pageMode: mode, spreadOffset: offset)
    }

    /// 3/3/2 pages over three sibling chapters — the #441 cumulative-pad
    /// shape: spacers land before chapters 1 and 2.
    private func threeChapters(mode: ReaderPageMode, offset: Int) -> ReaderWork {
        ReaderWork.assemble(clickedPath: "w/01",
                            chapters: [chapter("01", "w/01", 3),
                                       chapter("02", "w/02", 3),
                                       chapter("03", "w/03", 2)],
                            pageMode: mode, spreadOffset: offset)
    }

    // MARK: - ReadingDirection

    func testReadingDirectionRawValuesArePersistedForm() throws {
        XCTAssertEqual(ReadingDirection.rightToLeft.rawValue, "rtl")
        XCTAssertEqual(ReadingDirection.leftToRight.rawValue, "ltr")
        XCTAssertEqual(ReadingDirection(rawValue: "rtl"), .rightToLeft)
        XCTAssertNil(ReadingDirection(rawValue: "ttb"))
        XCTAssertEqual(ReadingDirection.allCases, [.rightToLeft, .leftToRight])
        let data = try JSONEncoder().encode([ReadingDirection.leftToRight])
        XCTAssertEqual(String(data: data, encoding: .utf8), "[\"ltr\"]")
        let back = try JSONDecoder().decode([ReadingDirection].self, from: data)
        XCTAssertEqual(back, [.leftToRight])
    }

    // MARK: - PagerStrip

    func testPagerStripRTLPutsSpreadZeroRightmost() {
        let strip = PagerStrip(count: 5, pitch: 100, direction: .rightToLeft)
        XCTAssertEqual(strip.contentWidth, 500)
        XCTAssertEqual(strip.slot(of: 0), 4)
        XCTAssertEqual(strip.slot(of: 4), 0)
        XCTAssertEqual(strip.offsetX(of: 0), 400)
        XCTAssertEqual(strip.offsetX(of: 1), 300)
        XCTAssertEqual(strip.offsetX(of: 4), 0)
    }

    func testPagerStripLTRIsIdentity() {
        let strip = PagerStrip(count: 5, pitch: 100, direction: .leftToRight)
        XCTAssertEqual(strip.contentWidth, 500)
        XCTAssertEqual(strip.slot(of: 0), 0)
        XCTAssertEqual(strip.slot(of: 4), 4)
        XCTAssertEqual(strip.offsetX(of: 0), 0)
        XCTAssertEqual(strip.offsetX(of: 3), 300)
    }

    func testPagerStripRoundTripsBothDirections() {
        // A non-integral pitch (an iPhone landscape peek pitch) must
        // still map every settled offset back to its own spread.
        for direction in ReadingDirection.allCases {
            let strip = PagerStrip(count: 7, pitch: 287.35, direction: direction)
            for s in 0..<7 {
                let x = strip.offsetX(of: s)
                XCTAssertEqual(strip.spreadPosition(atOffsetX: x), CGFloat(s),
                               accuracy: 1e-9, "\(direction) spread \(s)")
                XCTAssertEqual(strip.nearestSpread(atOffsetX: x), s,
                               "\(direction) spread \(s)")
            }
        }
    }

    func testSpreadPositionFractionalRTLDecreasesWithX() {
        let strip = PagerStrip(count: 5, pitch: 100, direction: .rightToLeft)
        // x=160 → slot 1.6 → spread 4-1.6 = 2.4.
        XCTAssertEqual(strip.spreadPosition(atOffsetX: 160), 2.4, accuracy: 1e-9)
        XCTAssertEqual(strip.spreadPosition(atOffsetX: 140), 2.6, accuracy: 1e-9)
        XCTAssertGreaterThan(strip.spreadPosition(atOffsetX: 100),
                             strip.spreadPosition(atOffsetX: 200))
        XCTAssertEqual(strip.nearestSpread(atOffsetX: 160), 2)
        XCTAssertEqual(strip.nearestSpread(atOffsetX: 140), 3)
    }

    func testSpreadPositionFractionalLTR() {
        let strip = PagerStrip(count: 5, pitch: 100, direction: .leftToRight)
        XCTAssertEqual(strip.spreadPosition(atOffsetX: 240), 2.4, accuracy: 1e-9)
        XCTAssertEqual(strip.nearestSpread(atOffsetX: 240), 2)
        XCTAssertEqual(strip.nearestSpread(atOffsetX: 260), 3)
    }

    func testSpreadPositionExtrapolatesPastEdges() {
        // Bounce offsets keep their linear meaning — no clamping.
        let rtl = PagerStrip(count: 5, pitch: 100, direction: .rightToLeft)
        XCTAssertEqual(rtl.spreadPosition(atOffsetX: -50), 4.5, accuracy: 1e-9)
        XCTAssertEqual(rtl.spreadPosition(atOffsetX: 450), -0.5, accuracy: 1e-9)
        let ltr = PagerStrip(count: 5, pitch: 100, direction: .leftToRight)
        XCTAssertEqual(ltr.spreadPosition(atOffsetX: -50), -0.5, accuracy: 1e-9)
        XCTAssertEqual(ltr.spreadPosition(atOffsetX: 550), 5.5, accuracy: 1e-9)
    }

    func testNearestSpreadClampsToBook() {
        let rtl = PagerStrip(count: 5, pitch: 100, direction: .rightToLeft)
        XCTAssertEqual(rtl.nearestSpread(atOffsetX: -1000), 4)
        XCTAssertEqual(rtl.nearestSpread(atOffsetX: 10_000), 0)
        XCTAssertEqual(rtl.nearestSpread(atOffsetX: -.infinity), 4)
        XCTAssertEqual(rtl.nearestSpread(atOffsetX: .infinity), 0)
        let ltr = PagerStrip(count: 5, pitch: 100, direction: .leftToRight)
        XCTAssertEqual(ltr.nearestSpread(atOffsetX: -1000), 0)
        XCTAssertEqual(ltr.nearestSpread(atOffsetX: 10_000), 4)
        XCTAssertEqual(ltr.nearestSpread(atOffsetX: .nan), 0)
    }

    func testEmptyAndDegenerateStrips() {
        let empty = PagerStrip(count: 0, pitch: 100, direction: .rightToLeft)
        XCTAssertEqual(empty.contentWidth, 0)
        XCTAssertEqual(empty.nearestSpread(atOffsetX: 0), 0)
        XCTAssertEqual(empty.nearestSpread(atOffsetX: 250), 0)
        XCTAssertEqual(PagerStrip(count: -3, pitch: 100, direction: .leftToRight)
                        .contentWidth, 0)

        // One spread: slot 0 in either direction.
        let one = PagerStrip(count: 1, pitch: 100, direction: .rightToLeft)
        XCTAssertEqual(one.slot(of: 0), 0)
        XCTAssertEqual(one.offsetX(of: 0), 0)
        XCTAssertEqual(one.nearestSpread(atOffsetX: 80), 0)

        // pitch <= 0 has no geometry: position 0, nearest 0, no width.
        let flat = PagerStrip(count: 5, pitch: 0, direction: .rightToLeft)
        XCTAssertEqual(flat.contentWidth, 0)
        XCTAssertEqual(flat.spreadPosition(atOffsetX: 120), 0)
        XCTAssertEqual(flat.nearestSpread(atOffsetX: 120), 0)
        let negative = PagerStrip(count: 5, pitch: -10, direction: .leftToRight)
        XCTAssertEqual(negative.spreadPosition(atOffsetX: 120), 0)
        XCTAssertEqual(negative.contentWidth, 0)
    }

    /// ±2 around the position, clamped to the book; a peek strip shows the
    /// current slot and one neighbour each side.
    func testMaterializedSpreads() {
        let strip = PagerStrip(count: 10, pitch: 273, direction: .rightToLeft)
        XCTAssertEqual(strip.materializedSpreads(around: 5), 3...7)
        XCTAssertEqual(strip.materializedSpreads(around: 5.5), 3...8)
        XCTAssertEqual(strip.materializedSpreads(around: 0), 0...2)
        XCTAssertEqual(strip.materializedSpreads(around: 9), 7...9)
        XCTAssertEqual(strip.materializedSpreads(around: -1), 0...1)
        XCTAssertNil(PagerStrip(count: 0, pitch: 273, direction: .rightToLeft)
            .materializedSpreads(around: 0))
        XCTAssertNil(strip.materializedSpreads(around: .nan))
    }

    /// A tap on a peeking neighbour turns one step toward its side of the
    /// screen, in both reading directions; `spread(atContentX:)` tells
    /// whether a page shows there at all.
    func testTurnTowardTappedMargin() {
        let rtl = PagerStrip(count: 5, pitch: 100, direction: .rightToLeft)
        XCTAssertEqual(rtl.turn(towardMarginOnLeft: true), .next, "manga: the next page is left")
        XCTAssertEqual(rtl.turn(towardMarginOnLeft: false), .previous)
        let ltr = PagerStrip(count: 5, pitch: 100, direction: .leftToRight)
        XCTAssertEqual(ltr.turn(towardMarginOnLeft: true), .previous)
        XCTAssertEqual(ltr.turn(towardMarginOnLeft: false), .next)

        // RTL: spread 2 sits in slot 2 (x 200..<300); spread 3 is to its left.
        XCTAssertEqual(rtl.spread(atContentX: 150), 3)
        XCTAssertEqual(rtl.spread(atContentX: 250), 2)
        XCTAssertNil(rtl.spread(atContentX: -10), "an empty margin before the book")
        XCTAssertNil(rtl.spread(atContentX: 500), "past the end")
        XCTAssertEqual(ltr.spread(atContentX: 150), 1)
        XCTAssertNil(PagerStrip(count: 0, pitch: 100, direction: .leftToRight)
            .spread(atContentX: 10))
    }

    // MARK: - PeekStripCenterline

    /// Uneven page widths: the physical centre-to-centre distance is not
    /// the pager's uniform slot pitch, and continuous positions interpolate
    /// along that uneven centreline. Past both ends the bounce extrapolates
    /// at the uniform pitch, as `placePeekSpreads` does.
    func testPeekStripCenterlineUsesRealPageDistances() {
        let widths: [CGFloat] = [200, 600, 200, 400]
        let endPitch: CGFloat = 200
        let step = { (i: Int) in (widths[i] + widths[i + 1]) / 2 }
        func centreline(_ position: CGFloat) -> CGFloat {
            PeekStripCenterline.centerlineOffset(atSpreadPosition: position,
                                                 count: widths.count,
                                                 endPitch: endPitch, step: step)
        }
        func position(_ offset: CGFloat) -> CGFloat {
            PeekStripCenterline.spreadPosition(atCenterlineOffset: offset,
                                               count: widths.count,
                                               endPitch: endPitch, step: step)
        }

        XCTAssertEqual(centreline(0), 0, accuracy: 1e-9)
        XCTAssertEqual(centreline(1), 400, accuracy: 1e-9)
        XCTAssertEqual(centreline(1.5), 600, accuracy: 1e-9)
        XCTAssertEqual(centreline(2), 800, accuracy: 1e-9)
        XCTAssertEqual(centreline(3), 1100, accuracy: 1e-9)
        XCTAssertEqual(centreline(-0.5), -100, accuracy: 1e-9)
        XCTAssertEqual(centreline(3.5), 1200, accuracy: 1e-9)

        XCTAssertEqual(position(400), 1, accuracy: 1e-9)
        XCTAssertEqual(position(600), 1.5, accuracy: 1e-9)
        XCTAssertEqual(position(1100), 3, accuracy: 1e-9)
        XCTAssertEqual(position(-100), -0.5, accuracy: 1e-9)
        XCTAssertEqual(position(1200), 3.5, accuracy: 1e-9)
        for p: CGFloat in [-0.75, 0, 0.25, 1, 1.5, 2.75, 3, 3.8] {
            XCTAssertEqual(position(centreline(p)), p, accuracy: 1e-9, "round trip \(p)")
        }

        XCTAssertEqual(PeekStripCenterline.distance(fromSpreadPosition: 0,
                                                    toSpreadPosition: 1,
                                                    count: widths.count,
                                                    endPitch: endPitch, step: step),
                       400, accuracy: 1e-9,
                       "narrow → wide is two uniform pitches here")
        XCTAssertEqual(PeekStripCenterline.distance(fromSpreadPosition: 1,
                                                    toSpreadPosition: 0,
                                                    count: widths.count,
                                                    endPitch: endPitch, step: step),
                       -400, accuracy: 1e-9)
    }

    /// With one width for every page the centreline is exactly the uniform
    /// strip: the special peek math must not change normal equal-width books.
    func testPeekStripCenterlineOfEqualWidthsIsUniform() {
        let endPitch: CGFloat = 240
        let step: (Int) -> CGFloat = { _ in 240 }
        for p: CGFloat in [-0.5, 0, 0.4, 1, 2.5, 3, 4.2] {
            XCTAssertEqual(PeekStripCenterline.centerlineOffset(
                atSpreadPosition: p, count: 4, endPitch: endPitch, step: step),
                p * 240, accuracy: 1e-9, "centreline \(p)")
        }
        XCTAssertEqual(PeekStripCenterline.spreadPosition(
            atCenterlineOffset: 600, count: 4, endPitch: endPitch, step: step),
            2.5, accuracy: 1e-9)
    }

    // MARK: - tapIntent

    func testTapIntentForwardLeft() {
        XCTAssertEqual(tapIntent(frac: 0.0, tapForwardLeft: true, zoomed: false), .next)
        XCTAssertEqual(tapIntent(frac: 0.29, tapForwardLeft: true, zoomed: false), .next)
        XCTAssertEqual(tapIntent(frac: 0.30, tapForwardLeft: true, zoomed: false), .toggleChrome)
        XCTAssertEqual(tapIntent(frac: 0.50, tapForwardLeft: true, zoomed: false), .toggleChrome)
        XCTAssertEqual(tapIntent(frac: 0.70, tapForwardLeft: true, zoomed: false), .toggleChrome)
        XCTAssertEqual(tapIntent(frac: 0.71, tapForwardLeft: true, zoomed: false), .previous)
        XCTAssertEqual(tapIntent(frac: 1.0, tapForwardLeft: true, zoomed: false), .previous)
    }

    func testTapIntentForwardRight() {
        XCTAssertEqual(tapIntent(frac: 0.29, tapForwardLeft: false, zoomed: false), .previous)
        XCTAssertEqual(tapIntent(frac: 0.30, tapForwardLeft: false, zoomed: false), .toggleChrome)
        XCTAssertEqual(tapIntent(frac: 0.70, tapForwardLeft: false, zoomed: false), .toggleChrome)
        XCTAssertEqual(tapIntent(frac: 0.71, tapForwardLeft: false, zoomed: false), .next)
    }

    /// Zoomed: the edges do nothing, the center goes back to 1× (web
    /// zoom.js: the center zone means "back to 1.0" while zoomed).
    func testTapIntentZoomedEdgesDoNothingCenterResetsZoom() {
        for forwardLeft in [true, false] {
            XCTAssertEqual(tapIntent(frac: 0.29, tapForwardLeft: forwardLeft, zoomed: true),
                           TapIntent.none)
            XCTAssertEqual(tapIntent(frac: 0.71, tapForwardLeft: forwardLeft, zoomed: true),
                           TapIntent.none)
            XCTAssertEqual(tapIntent(frac: 0.30, tapForwardLeft: forwardLeft, zoomed: true),
                           .resetZoom)
            XCTAssertEqual(tapIntent(frac: 0.50, tapForwardLeft: forwardLeft, zoomed: true),
                           .resetZoom)
            XCTAssertEqual(tapIntent(frac: 0.70, tapForwardLeft: forwardLeft, zoomed: true),
                           .resetZoom)
        }
    }

    func testTapIntentAgreesWithZoneAction() {
        // tapIntent is a thin mapping over zoneAction — never its own zones.
        for i in 0...100 {
            let frac = Double(i) / 100
            for forwardLeft in [true, false] {
                let expected: TapIntent
                switch zoneAction(frac: frac, tapForwardLeft: forwardLeft) {
                case .toggleChrome: expected = .toggleChrome
                case .turn(let d): expected = d > 0 ? .next : .previous
                }
                XCTAssertEqual(tapIntent(frac: frac, tapForwardLeft: forwardLeft,
                                         zoomed: false), expected, "frac \(frac)")
            }
        }
    }

    // MARK: - DecodeMath

    func testFitDownscalesPortraitIntoBox() {
        let fit = DecodeMath.fitPixelSize(source: CGSize(width: 3000, height: 4000),
                                          box: CGSize(width: 1170, height: 2532))
        XCTAssertEqual(fit, CGSize(width: 1170, height: 1560))
        XCTAssertEqual(DecodeMath.maxPixelSize(source: CGSize(width: 3000, height: 4000),
                                               box: CGSize(width: 1170, height: 2532)),
                       1560)
    }

    func testFitDownscalesLandscapeIntoBox() {
        // scale = 1170/4000 → 1170 x 877.5 → height rounds to 878.
        let fit = DecodeMath.fitPixelSize(source: CGSize(width: 4000, height: 3000),
                                          box: CGSize(width: 1170, height: 2532))
        XCTAssertEqual(fit, CGSize(width: 1170, height: 878))
        XCTAssertEqual(DecodeMath.maxPixelSize(source: CGSize(width: 4000, height: 3000),
                                               box: CGSize(width: 1170, height: 2532)),
                       1170)
        // Height-bound fit: a landscape box limits by height instead.
        let tall = DecodeMath.fitPixelSize(source: CGSize(width: 1400, height: 2000),
                                           box: CGSize(width: 2532, height: 1170))
        XCTAssertEqual(tall, CGSize(width: 819, height: 1170))
    }

    /// A deep zoom on a 3× phone asks for a box a large scan fits whole:
    /// the decode is capped at `maxDecodePixels`, keeping the shape.
    func testFitIsCappedAtMaxDecodePixels() {
        let source = CGSize(width: 4000, height: 6000)
        let box = CGSize(width: 3840, height: 8064)   // 1280×2688 px, zoomed 3×
        let fit = DecodeMath.fitPixelSize(source: source, box: box)
        XCTAssertLessThanOrEqual(fit.width * fit.height, DecodeMath.maxDecodePixels)
        XCTAssertGreaterThan(fit.width * fit.height, DecodeMath.maxDecodePixels * 0.99)
        XCTAssertEqual(fit.width / fit.height, 4000.0 / 6000.0, accuracy: 0.002)
        XCTAssertEqual(CGFloat(DecodeMath.maxPixelSize(source: source, box: box)),
                       max(fit.width, fit.height).rounded(.up))
        // A display-size box on the largest screen stays under the cap.
        let ipad = DecodeMath.fitPixelSize(source: CGSize(width: 3000, height: 4000),
                                           box: CGSize(width: 2176, height: 2816))
        XCTAssertEqual(ipad, CGSize(width: 2112, height: 2816))
    }

    func testFitNeverUpscales() {
        let small = CGSize(width: 800, height: 600)
        XCTAssertEqual(DecodeMath.fitPixelSize(source: small,
                                               box: CGSize(width: 2000, height: 2000)),
                       small)
        XCTAssertEqual(DecodeMath.maxPixelSize(source: small,
                                               box: CGSize(width: 2000, height: 2000)),
                       800)
    }

    func testFitKeepsAtLeastOnePixel() {
        let fit = DecodeMath.fitPixelSize(source: CGSize(width: 10_000, height: 1),
                                          box: CGSize(width: 100, height: 100))
        XCTAssertEqual(fit, CGSize(width: 100, height: 1))
    }

    func testFitZeroOrNegativeSizesReturnSource() {
        let src = CGSize(width: 3000, height: 4000)
        XCTAssertEqual(DecodeMath.fitPixelSize(source: src, box: CGSize(width: 0, height: 100)),
                       src)
        XCTAssertEqual(DecodeMath.fitPixelSize(source: src, box: CGSize(width: 100, height: -1)),
                       src)
        XCTAssertEqual(DecodeMath.maxPixelSize(source: src, box: CGSize(width: 0, height: 0)),
                       4000)
        let empty = CGSize(width: 0, height: 0)
        XCTAssertEqual(DecodeMath.fitPixelSize(source: empty,
                                               box: CGSize(width: 100, height: 100)),
                       empty)
        // A zero source still yields a valid ImageIO argument.
        XCTAssertEqual(DecodeMath.maxPixelSize(source: empty,
                                               box: CGSize(width: 100, height: 100)),
                       1)
    }

    func testZoomResolutionFactorStaysAtOneBelowThreshold() {
        for scale: CGFloat in [0.5, 1, 1.2, 1.49] {
            XCTAssertEqual(DecodeMath.zoomResolutionFactor(forZoomScale: scale), 1,
                           "scale \(scale)")
        }
    }

    func testZoomResolutionFactorFollowsZoomUpToCap() {
        XCTAssertEqual(DecodeMath.zoomResolutionFactor(forZoomScale: 1.5), 1.5)
        XCTAssertEqual(DecodeMath.zoomResolutionFactor(forZoomScale: 2.5), 2.5)
        XCTAssertEqual(DecodeMath.zoomResolutionFactor(forZoomScale: 3), 3)
        // Both readers allow zooming past the cap (solo 4×, paired 5×).
        XCTAssertEqual(DecodeMath.zoomResolutionFactor(forZoomScale: 5),
                       DecodeMath.maxZoomResolutionFactor)
    }

    func testZoomResolutionFactorRejectsNonFiniteScale() {
        XCTAssertEqual(DecodeMath.zoomResolutionFactor(forZoomScale: .nan), 1)
        XCTAssertEqual(DecodeMath.zoomResolutionFactor(forZoomScale: .infinity), 1)
    }

    // MARK: - PrefetchPlan

    func testPrefetchOrderSingleMode() {
        let w = book(10, mode: .single)
        // s, s+1, s-1, s+2, s-2, s+3, s+4 (defaults ahead 4 / behind 2).
        XCTAssertEqual(PrefetchPlan.pages(around: 5, in: w), [5, 6, 4, 7, 3, 8, 9])
        XCTAssertEqual(PrefetchPlan.pages(around: 5, in: w, ahead: 1, behind: 3),
                       [5, 6, 4, 3, 2])
        XCTAssertEqual(PrefetchPlan.pages(around: 5, in: w, ahead: 0, behind: 0), [5])
        // Negative reach behaves like 0.
        XCTAssertEqual(PrefetchPlan.pages(around: 5, in: w, ahead: -2, behind: -1), [5])
    }

    func testPrefetchOrderSpreadModeFlattensPages() {
        // spreads [[0,1],[2,3],[4,5],[6,7],[8,9]]
        let w = book(10, mode: .spread)
        XCTAssertEqual(PrefetchPlan.pages(around: 2, in: w, ahead: 1, behind: 1),
                       [4, 5, 6, 7, 2, 3])
        XCTAssertEqual(PrefetchPlan.pages(around: 2, in: w),
                       [4, 5, 6, 7, 2, 3, 8, 9, 0, 1])
    }

    func testPrefetchAtEdgesSkipsOutOfRange() {
        let w = book(10, mode: .single)
        XCTAssertEqual(PrefetchPlan.pages(around: 0, in: w), [0, 1, 2, 3, 4])
        XCTAssertEqual(PrefetchPlan.pages(around: 9, in: w), [9, 8, 7])
        // Out-of-range spreads clamp into the book first.
        XCTAssertEqual(PrefetchPlan.pages(around: 99, in: w), [9, 8, 7])
        XCTAssertEqual(PrefetchPlan.pages(around: -3, in: w), [0, 1, 2, 3, 4])
    }

    func testPrefetchNeverReturnsSpacers() {
        // 3/3/2 offset 0: spacers at 3 and 7, spreads
        // [[0,1],[2],[4,5],[6],[8,9]].
        let w = threeChapters(mode: .spread, offset: 0)
        let plan = PrefetchPlan.pages(around: 1, in: w)
        XCTAssertEqual(plan, [2, 4, 5, 0, 1, 6, 8, 9])
        XCTAssertFalse(plan.contains { w.images[$0].isSpacer })
        XCTAssertEqual(Set(plan).count, plan.count)
    }

    func testPrefetchEmptyWork() {
        let none = ReaderWork.assemble(clickedPath: "a", chapters: [],
                                       pageMode: .single, spreadOffset: 0)
        XCTAssertEqual(PrefetchPlan.pages(around: 0, in: none), [])
        XCTAssertEqual(PrefetchPlan.pages(around: 0, in: book(0, mode: .spread)), [])
        XCTAssertEqual(PrefetchPlan.pages(around: 0, in: none, heading: .backward), [])
    }

    func testPrefetchHeadingFromMove() {
        XCTAssertEqual(PrefetchPlan.Heading(from: 3, to: 4), .forward)
        XCTAssertEqual(PrefetchPlan.Heading(from: 3, to: 9), .forward)
        XCTAssertEqual(PrefetchPlan.Heading(from: 4, to: 3), .backward)
        XCTAssertEqual(PrefetchPlan.Heading(from: 9, to: 0), .backward)
        XCTAssertNil(PrefetchPlan.Heading(from: 3, to: 3))
        XCTAssertEqual(PrefetchPlan.Heading.forward.step, 1)
        XCTAssertEqual(PrefetchPlan.Heading.backward.step, -1)
    }

    func testPrefetchHeadingBackwardMirrorsTheWindow() {
        let w = book(10, mode: .single)
        // s, s-1, s+1, s-2, s+2, s-3, s-4: four spreads the way the reader
        // is paging, two the other way, the paging side first at each step.
        XCTAssertEqual(PrefetchPlan.pages(around: 5, in: w, heading: .backward),
                       [5, 4, 6, 3, 7, 2, 1])
        // ahead/behind count along the heading.
        XCTAssertEqual(PrefetchPlan.pages(around: 5, in: w, heading: .backward,
                                          ahead: 1, behind: 3),
                       [5, 4, 6, 7, 8])
        // Forward is the default and keeps the original order.
        XCTAssertEqual(PrefetchPlan.pages(around: 5, in: w, heading: .forward),
                       PrefetchPlan.pages(around: 5, in: w))
    }

    func testPrefetchHeadingBackwardWarmsWhatForwardLeavesCold() {
        // Paging back from spread 7: the forward window reaches only two
        // spreads back (to 5), so a quick run of back turns outpaces it;
        // heading backward it reaches four (to 3).
        let w = book(10, mode: .single)
        let forward = PrefetchPlan.pages(around: 7, in: w)
        let backward = PrefetchPlan.pages(around: 7, in: w, heading: .backward)
        for page in [3, 4] {
            XCTAssertFalse(forward.contains(page), "page \(page)")
            XCTAssertTrue(backward.contains(page), "page \(page)")
        }
        // The page just turned away from stays warm for a turn back.
        XCTAssertTrue(backward.contains(8))
    }

    func testPrefetchHeadingBackwardAtEdges() {
        let w = book(10, mode: .single)
        XCTAssertEqual(PrefetchPlan.pages(around: 9, in: w, heading: .backward),
                       [9, 8, 7, 6, 5])
        XCTAssertEqual(PrefetchPlan.pages(around: 0, in: w, heading: .backward), [0, 1, 2])
        XCTAssertEqual(PrefetchPlan.pages(around: 42, in: w, heading: .backward),
                       [9, 8, 7, 6, 5])
    }

    func testPrefetchHeadingBackwardSpreadModeFlattensPages() {
        // spreads [[0,1],[2,3],[4,5],[6,7],[8,9]]
        let w = book(10, mode: .spread)
        XCTAssertEqual(PrefetchPlan.pages(around: 2, in: w, heading: .backward),
                       [4, 5, 2, 3, 6, 7, 0, 1, 8, 9])
        // 3/3/2 offset 0: spreads [[0,1],[2],[4,5],[6],[8,9]], no spacers.
        let chapters = threeChapters(mode: .spread, offset: 0)
        let plan = PrefetchPlan.pages(around: 3, in: chapters, heading: .backward)
        XCTAssertEqual(plan, [6, 4, 5, 8, 9, 2, 0, 1])
        XCTAssertFalse(plan.contains { chapters.images[$0].isSpacer })
    }

    // MARK: - chapter helpers

    func testSingleModeSpreadsSkipSpacers() {
        // Single mode still pads (assemble pads with offset 0), but the
        // spacers drop out of spreads: [[0],[1],[2],[4],[5],[6],[8],[9]].
        let w = threeChapters(mode: .single, offset: 0)
        XCTAssertEqual(w.spreads, [[0], [1], [2], [4], [5], [6], [8], [9]])
    }

    func testNextChapterFirstPageLandsOnRealPage() {
        let w = threeChapters(mode: .spread, offset: 0)
        XCTAssertEqual(w.nextChapterFirstPage(after: 0), 4)
        XCTAssertEqual(w.nextChapterFirstPage(after: 2), 4)
        // The spacer at 3 belongs to chapter 0.
        XCTAssertEqual(w.nextChapterFirstPage(after: 3), 4)
        XCTAssertEqual(w.nextChapterFirstPage(after: 4), 8)
        XCTAssertEqual(w.nextChapterFirstPage(after: 6), 8)
        XCTAssertNil(w.nextChapterFirstPage(after: 8))
        XCTAssertNil(w.nextChapterFirstPage(after: 9))
        for c in 0..<2 {
            let page = w.nextChapterFirstPage(after: w.boundaries[c])
            XCTAssertFalse(w.images[page ?? 0].isSpacer)
        }
    }

    func testPreviousChapterFirstPage() {
        let w = threeChapters(mode: .spread, offset: 0)
        XCTAssertEqual(w.previousChapterFirstPage(before: 9), 4)
        XCTAssertEqual(w.previousChapterFirstPage(before: 8), 4)
        XCTAssertEqual(w.previousChapterFirstPage(before: 6), 0)
        XCTAssertEqual(w.previousChapterFirstPage(before: 4), 0)
        XCTAssertNil(w.previousChapterFirstPage(before: 2))
        XCTAssertNil(w.previousChapterFirstPage(before: 0))
    }

    func testChapterJumpsSkipLeadingSpacerOffset1() {
        // 3/3/2 offset 1: spacers at 0, 4, 8; boundaries [1,5,9];
        // spreads [[1,2],[3],[5,6],[7],[9,10]].
        let w = threeChapters(mode: .spread, offset: 1)
        XCTAssertEqual(w.boundaries, [1, 5, 9])
        XCTAssertEqual(w.nextChapterFirstPage(after: 1), 5)
        XCTAssertEqual(w.nextChapterFirstPage(after: 7), 9)
        XCTAssertNil(w.nextChapterFirstPage(after: 10))
        XCTAssertEqual(w.previousChapterFirstPage(before: 9), 5)
        // Chapter 0's first REAL page is 1, never the leading spacer 0.
        XCTAssertEqual(w.previousChapterFirstPage(before: 5), 1)
        XCTAssertNil(w.previousChapterFirstPage(before: 1))
    }

    func testChapterJumpsSkipPagelessChapter() {
        // Defensive: a chapter without pages (3/0/2, offset 0) has an
        // empty range [4,4); jumps go straight past it.
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 0),
                                               chapter("03", "w/03", 2)],
                                    pageMode: .spread, spreadOffset: 0)
        XCTAssertEqual(w.boundaries, [0, 4, 4])
        XCTAssertEqual(w.nextChapterFirstPage(after: 0), 4)
        XCTAssertEqual(w.previousChapterFirstPage(before: 5), 0)
    }

    func testSingleChapterHasNoChapterJumps() {
        let w = book(5, mode: .spread)
        XCTAssertNil(w.nextChapterFirstPage(after: 0))
        XCTAssertNil(w.nextChapterFirstPage(after: 4))
        XCTAssertNil(w.previousChapterFirstPage(before: 4))
    }

    func testIsLastSpread() {
        let w = book(5, mode: .spread)   // [[0,1],[2,3],[4]]
        XCTAssertFalse(w.isLastSpread(0))
        XCTAssertFalse(w.isLastSpread(1))
        XCTAssertTrue(w.isLastSpread(2))
        XCTAssertTrue(w.isLastSpread(3))
        let cross = threeChapters(mode: .spread, offset: 0)
        XCTAssertFalse(cross.isLastSpread(3))
        XCTAssertTrue(cross.isLastSpread(4))
        XCTAssertTrue(book(0, mode: .single).isLastSpread(0))
    }
}
