import XCTest
@testable import BookqCore

/// Pins the paper of a page turn: the elastic bend, that the sheet neither
/// stretches nor comes loose from its spine wherever the finger pulls it,
/// that its edge is where the finger is, and that both ends of a turn are
/// flat paper — what the hand-over to the resting page relies on.
final class PaperFoldTests: XCTestCase {
    private let sheet = CurlSheet(width: 400, height: 600, roll: 220)
    private let bend = PaperBend.standard

    /// Every pose a turn or a finger can bring the sheet to.
    private func poses(every step: Double = 12.5,
                       _ body: (_ edge: Double, _ hold: Double, _ lean: Double) -> Void) {
        for edge in stride(from: -400.0, through: 400, by: step) {
            for hold in stride(from: 0.0, through: 600, by: 60) {
                for lean in [-4, -0.5, -0.08, 0, 0.08, 0.5, 4] { body(edge, hold, lean) }
            }
        }
    }

    private func distance(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        let d = a - b
        return (d * d).sum().squareRoot()
    }

    // MARK: - The bend

    func testBendIsTheElasticCurveBetweenTwoPlates() {
        // Closed form of the two-point bend: the paper in it is B = ∫dφ/√sin φ
        // = 5.2441 long for a curvature of √sin φ, it is ∫√sin φ dφ / B high
        // and sticks out by 2/B.
        XCTAssertEqual(bend.thickness, 2.396280469 / 5.244115108, accuracy: 1e-4)
        XCTAssertEqual(bend.overhang, 2 / 5.244115108, accuracy: 1e-4)
        let start = bend.sample(at: 0), middle = bend.sample(at: 0.5), end = bend.sample(at: 1)
        XCTAssertEqual(start, .init(across: 0, height: 0, angle: 0))
        XCTAssertEqual(middle.angle, .pi / 2, accuracy: 1e-6)
        XCTAssertEqual(middle.height, bend.thickness / 2, accuracy: 1e-6)
        // Folded back, the paper starts right above where it left.
        XCTAssertEqual(end.across, 0, accuracy: 1e-9)
        XCTAssertEqual(end.angle, .pi, accuracy: 1e-9)
    }

    func testBendDoesNotStretch() {
        // The chords of the table are the paper's length (the curve between
        // two samples turns by under 5°).
        for (a, b) in zip(bend.samples, bend.samples.dropFirst()) {
            let chord = ((b.across - a.across) * (b.across - a.across)
                + (b.height - a.height) * (b.height - a.height)).squareRoot()
            XCTAssertEqual(chord * 64, 1, accuracy: 2e-3)
            XCTAssertGreaterThan(b.angle, a.angle)
            XCTAssertLessThan(b.angle - a.angle, 0.09)
        }
    }

    func testPulledPositionInvertsTheBend() {
        for i in 0...100 {
            let pull = Double(i) / 100
            let s = bend.position(pulledBy: pull)
            XCTAssertEqual(s - bend.sample(at: s).across, pull, accuracy: 1e-9)
        }
    }

    // MARK: - The fold

    func testTurnStartsAndEndsFlat() {
        for hold in [0.0, 200, 600] {
            for lean in [-0.5, 0, 0.5] {
                let before = PaperFold(sheet: sheet, edge: 400, hold: hold, lean: lean)
                let after = PaperFold(sheet: sheet, edge: -400, hold: hold, lean: lean)
                for u in stride(from: 0.0, through: 400, by: 50) {
                    for v in stride(from: 0.0, through: 600, by: 100) {
                        XCTAssertEqual(before.place([u, v]), [u, v, 0])
                        XCTAssertLessThan(distance(after.place([u, v]), [-u, v, 0]), 1e-6)
                    }
                }
                XCTAssertEqual(before.height, 0)
                XCTAssertEqual(after.height, 0, accuracy: 1e-9)
            }
        }
    }

    func testEdgeOfThePaperIsWhereTheFingerIs() {
        poses { edge, hold, lean in
            let fold = PaperFold(sheet: sheet, edge: edge, hold: hold, lean: lean)
            // The point of the outer edge (or its extension, past a corner)
            // that the fold brings to the finger.
            let slope = fold.normal.y / fold.normal.x
            let point = fold.place([400, hold + slope * (400 - edge)])
            XCTAssertEqual(point.x, edge, accuracy: 1e-6)
            XCTAssertEqual(point.y, hold, accuracy: 1e-6)
        }
    }

    func testSpineNeverLifts() {
        poses { edge, hold, lean in
            let fold = PaperFold(sheet: sheet, edge: edge, hold: hold, lean: lean)
            for v in [0.0, 300, 600] {
                XCTAssertLessThanOrEqual(fold.lifted([0, v]), 1e-6,
                                         "edge \(edge) hold \(hold) lean \(lean)")
            }
        }
    }

    func testPaperDoesNotStretch() {
        poses(every: 80) { edge, hold, lean in
            let fold = PaperFold(sheet: sheet, edge: edge, hold: hold, lean: lean)
            // Along any line on the paper, neighbouring points stay as far
            // apart in space as they are on the paper.
            for direction in [SIMD2(1.0, 0), SIMD2(0.0, 1), SIMD2(0.6, 0.8)] {
                var last = fold.place(direction * 0)
                for i in 1...200 {
                    let next = fold.place(direction * Double(i))
                    let step = distance(last, next)
                    XCTAssertLessThan(step, 1.0001)
                    // A chord across a tight bend is shorter than the paper.
                    if fold.bend > 60 || fold.bend < 1e-6 && abs(fold.lifted(direction * Double(i))) > 1 {
                        XCTAssertGreaterThan(step, 0.98)
                    }
                    last = next
                }
            }
        }
    }

    func testFoldMovesSmoothlyWithTheFinger() {
        // One point of finger never moves any part of the paper by more than
        // a few points: no jump anywhere in a turn, at the ends included.
        for hold in [0.0, 60, 300, 560, 600] {
            for lean in [-0.4, 0, 0.4] {
                var last = PaperFold(sheet: sheet, edge: 400, hold: hold, lean: lean)
                for edge in stride(from: 399.0, through: -400, by: -1) {
                    let next = PaperFold(sheet: sheet, edge: edge, hold: hold, lean: lean)
                    for p in [SIMD2(400.0, 0), [400, 600], [200, 300], [390, 300]] {
                        XCTAssertLessThan(distance(last.place(p), next.place(p)), 24,
                                          "edge \(edge) hold \(hold) lean \(lean) p \(p)")
                    }
                    last = next
                }
            }
        }
    }

    func testNearerCornerLeadsAndTheFoldStraightensOut() {
        // Held near the bottom, the bottom corner is lifted first.
        let low = PaperFold(sheet: sheet, edge: 200, hold: 560, lean: PaperFold.lead(hold: 560 / 600))
        XCTAssertGreaterThan(low.lifted([400, 600]), low.lifted([400, 0]) + 60)
        let high = PaperFold(sheet: sheet, edge: 200, hold: 40, lean: PaperFold.lead(hold: 40 / 600))
        XCTAssertGreaterThan(high.lifted([400, 0]), high.lifted([400, 600]) + 60)
        // Whatever the finger asks for, and wherever it holds the sheet, the
        // sheet comes down square.
        for (hold, lean) in [(300.0, 4.0), (0, -4), (600, 4)] {
            let landing = PaperFold(sheet: sheet, edge: -396, hold: hold, lean: lean)
            XCTAssertLessThan(abs(landing.normal.y), 0.02)
            XCTAssertLessThan(landing.height, 2)
            // Where `CurlBook` calls it down, no part of it is off by a point.
            let down = PaperFold(sheet: sheet, edge: -399.9, hold: hold, lean: lean)
            for v in [0.0, 600] {
                XCTAssertLessThan(distance(down.place([400, v]), [-400, v, 0]), 1)
            }
        }
    }

    func testRollKeepsItsSizeInTheMiddleOfATurn() {
        // Soft paper, not a crease: anywhere between the first and the last
        // fifth, held anywhere and pulled any way.
        poses { edge, hold, lean in
            guard abs(edge) <= 240 else { return }
            let fold = PaperFold(sheet: sheet, edge: edge, hold: hold, lean: lean)
            XCTAssertGreaterThan(fold.bend, 80, "edge \(edge) hold \(hold) lean \(lean)")
            XCTAssertLessThanOrEqual(fold.bend, sheet.roll)
        }
    }

    // MARK: - The mesh

    func testStripCoversTheWholeSheetOnce() {
        poses { edge, hold, lean in
            let fold = PaperFold(sheet: sheet, edge: edge, hold: hold, lean: lean)
            let points = fold.strip(of: sheet)
            XCTAssertLessThanOrEqual(points.count, 2 * (65 + 4))
            // The triangles all wind the same way and add up to the sheet.
            var area = 0.0
            for i in 0..<max(points.count - 2, 0) {
                let a = points[i + 1] - points[i], b = points[i + 2] - points[i]
                let twice = (a.x * b.y - a.y * b.x) * (i % 2 == 0 ? -1 : 1)
                XCTAssertGreaterThan(twice, -1e-6)
                area += twice / 2
            }
            XCTAssertEqual(area, 400 * 600, accuracy: 0.01, "edge \(edge) hold \(hold) lean \(lean)")
        }
    }

    func testStripBeginsWhereThePaperDoes() {
        let loose = CurlSheet(width: 400, height: 600, roll: 200, margin: 40)
        let fold = PaperFold(sheet: loose, edge: 120, hold: 500, lean: 0.4)
        let points = fold.strip(of: loose)
        XCTAssertEqual(points.map(\.x).min(), 40)
        XCTAssertEqual(points.map(\.x).max(), 400)
        var area = 0.0
        for i in 0..<(points.count - 2) {
            let a = points[i + 1] - points[i], b = points[i + 2] - points[i]
            area += abs(a.x * b.y - a.y * b.x) / 2
        }
        XCTAssertEqual(area, 360 * 600, accuracy: 0.01)
    }

    func testStripIsFineEnoughInTheBend() {
        // Between two lines of the strip the paper turns by less than 5°.
        let fold = PaperFold(sheet: sheet, edge: 100, hold: 500, lean: 0.3)
        let lines = stride(from: 0, to: fold.strip(of: sheet).count, by: 2)
            .map { fold.lifted(fold.strip(of: sheet)[$0]) }
        func angle(_ t: Double) -> Double { bend.sample(at: t / fold.bend).angle }
        for (a, b) in zip(lines, lines.dropFirst()) {
            XCTAssertLessThan(angle(b) - angle(a), 5 * .pi / 180)
        }
    }

    func testOutOfRangeInputsStayOnThePaper() {
        let far = PaperFold(sheet: sheet, edge: 9000, hold: -50, lean: 0)
        XCTAssertEqual(far.place([400, 300]), [400, 300, 0])
        let over = PaperFold(sheet: sheet, edge: -9000, hold: 9000, lean: 100)
        XCTAssertLessThan(distance(over.place([400, 300]), [-400, 300, 0]), 1e-6)
    }
}
