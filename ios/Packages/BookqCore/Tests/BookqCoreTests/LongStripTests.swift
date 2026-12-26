import XCTest
@testable import BookqCore

final class LongStripTests: XCTestCase {
    private let portrait = CGSize(width: 402, height: 874)

    func testWhatCountsAsALongStrip() {
        XCTAssertTrue(LongStrip.isLong(width: 400, height: 1000))
        XCTAssertFalse(LongStrip.isLong(width: 401, height: 1000))
        XCTAssertTrue(LongStrip.isLong(width: 400, height: 6000))
        XCTAssertFalse(LongStrip.isLong(width: 80, height: 120))
        XCTAssertFalse(LongStrip.isLong(width: 0, height: 0))
        XCTAssertFalse(LongStrip.isLong(width: 0, height: 1000))
        XCTAssertFalse(LongStrip.isLong(width: 400, height: 0))
    }

    func testDisplayWidth() {
        XCTAssertEqual(LongStrip.displayWidth(in: CGSize(width: 402, height: 874)), 402)
        XCTAssertEqual(LongStrip.displayWidth(in: CGSize(width: 874, height: 402)), 480)
        XCTAssertEqual(LongStrip.displayWidth(in: CGSize(width: 820, height: 1180)), 820)
        XCTAssertEqual(LongStrip.displayWidth(in: CGSize(width: 1180, height: 820)), 738, accuracy: 1e-9)
        XCTAssertEqual(LongStrip.displayWidth(in: CGSize(width: 1920, height: 1080)), 972)
        XCTAssertEqual(LongStrip.displayHeight(sourceWidth: 400, sourceHeight: 6000,
                                               in: CGSize(width: 402, height: 874)),
                       6030, accuracy: 1e-9)
        XCTAssertEqual(LongStrip.displayHeight(sourceWidth: 400, sourceHeight: 6000,
                                               in: CGSize(width: 874, height: 402)),
                       7200, accuracy: 1e-9)
    }

    private func stops(cuts: [Double], height: CGFloat = 6030, window: CGFloat = 874) -> [CGFloat] {
        LongStrip.stageStops(height: height, cuts: cuts, window: window)
    }

    func testStepsEndAtTheCuts() {
        XCTAssertEqual(stops(cuts: []), [0, 743, 1486, 2229, 2972, 3715, 4457, 5156])
        let spaced = stride(from: 580.0, through: 5980.0, by: 600.0).map { $0 / 6000.0 }
        XCTAssertEqual(stops(cuts: spaced),
                       [0, 447, 1050, 1653, 2256, 2859, 3462, 4065, 4668, 5156])
        XCTAssertEqual(stops(cuts: [0.02]), stops(cuts: []))
        let short = stops(cuts: [], height: 890)
        XCTAssertEqual(short, [8], "one stage")
        XCTAssertNil(LongStrip.next(from: 8, stops: short, window: 874),
                     "next turns the page")
    }

    func testTheNextStepIsCountedFromWhatIsSeen() {
        let s = stops(cuts: [])
        XCTAssertEqual(LongStrip.next(from: 0, stops: s, window: 874), 743)
        XCTAssertEqual(LongStrip.next(from: 700, stops: s, window: 874), 1486)
        XCTAssertEqual(LongStrip.next(from: 5100, stops: s, window: 874), 5156)
        XCTAssertNil(LongStrip.next(from: 5155, stops: s, window: 874))
        XCTAssertEqual(LongStrip.previous(from: 5156, stops: s, window: 874), 4457)
        XCTAssertEqual(LongStrip.previous(from: 60, stops: s, window: 874), 0)
        XCTAssertNil(LongStrip.previous(from: 2, stops: s, window: 874))
    }

    func testTheStageWindowIsTheNarrowerVisibleFraction() {
        // 400×6000 on a 402×874 device: full 6030, visible fraction ≈14.5%.
        // On a 1920×1080 projection: full 14580, visible fraction ≈7.4%.
        // Converted back to the device strip, the stage window is ≈446.7.
        let narrow = LongStrip.stageWindow(deviceWindow: 874, deviceFullHeight: 6030,
                                           externalWindow: 1080, externalFullHeight: 14580)
        XCTAssertEqual(narrow, 446.6666667, accuracy: 1e-6)
        // A projection whose visible fraction is wider than the device's
        // does not widen the device's own steps.
        let wide = LongStrip.stageWindow(deviceWindow: 874, deviceFullHeight: 6030,
                                         externalWindow: 1200, externalFullHeight: 8000)
        XCTAssertEqual(wide, 874, accuracy: 1e-9)
    }

    func testDepthSurvivesARotation() {
        let p = CGSize(width: 402, height: 874)
        let l = CGSize(width: 874, height: 402)
        let hP = LongStrip.displayHeight(sourceWidth: 400, sourceHeight: 6000, in: p)
        let hL = LongStrip.displayHeight(sourceWidth: 400, sourceHeight: 6000, in: l)
        let depth = LongStrip.depth(position: 3015, fullHeight: hP)
        XCTAssertEqual(depth, 0.5, accuracy: 1e-9)
        let rotated = LongStrip.position(depth: depth, fullHeight: hL, window: l.height)
        XCTAssertEqual(rotated, 3600)
        XCTAssertEqual(LongStrip.position(depth: depth, fullHeight: hP, window: p.height), 3015)
        let clamped = LongStrip.position(depth: 0.95, fullHeight: hL, window: l.height)
        XCTAssertEqual(clamped, 6798)
        XCTAssertLessThan(clamped, 6840)
        // The chosen depth has a logical position beyond what this window
        // can show; the clamped form above is only the visual offset.
        XCTAssertEqual(LongStrip.logicalPosition(depth: 0.95, fullHeight: hL), 6840)
    }
}
