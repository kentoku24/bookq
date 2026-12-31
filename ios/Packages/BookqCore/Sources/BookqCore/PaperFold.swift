import Foundation

// The paper of the reader's page turn (iOS, spec 2026-12-25-ios-page-curl).
// One sheet, folded back on itself along one straight line: everything the
// GPU draws follows from where that line lies and how much paper is in the
// bend. Pure math, so `swift test` pins it on macOS and Linux; the shaders
// evaluate the same formulas per vertex and per pixel.
//
// Sheet coordinates: `u` runs from the spine (0) to the sheet's outer edge
// (`width`), `v` from its top (0) to its bottom (`height`). Turned over, the
// sheet lies at −u.

/// The curve paper takes where it is folded back on itself: the elastic
/// curve of a sheet held between two parallel plates (the "two-point bend"
/// that foldable displays and optical fibres are tested with).
///
/// Its curvature is ∝ √sin φ, where φ is the angle the paper has turned
/// through: nothing at both ends, tightest in the middle. A cylinder's
/// curvature jumps from 0 to 1/r where the flat paper meets the roll, which
/// shows as a crease in the shading; this curve has no such line.
///
/// Tabulated once for a bend holding a unit length of paper. The table goes
/// to the GPU as it is, and everything here interpolates it the same way
/// the shaders do, so the two agree on where every point of the paper is.
public struct PaperBend: Sendable {
    public struct Sample: Equatable, Sendable {
        /// How far the paper has got across the fold, away from the flat part.
        public var across: Double
        /// Height over the flat part.
        public var height: Double
        /// Angle turned through: 0 lying flat … π folded back.
        public var angle: Double
    }

    public static let standard = PaperBend(intervals: 64)

    /// Evenly spaced along the paper, both ends included.
    public let samples: [Sample]

    /// Height of the folded-back paper over the flat part, per unit of paper
    /// in the bend (≈ 0.457).
    public var thickness: Double { samples[samples.count - 1].height }

    /// How far the bend sticks out beyond the line where it starts, per unit
    /// of paper in it (≈ 0.381).
    public var overhang: Double { samples[samples.count / 2].across }

    init(intervals: Int) {
        // ds = dφ / √sin φ, up to the length's scale. The integrand is
        // infinite at φ = 0, so integrate over w = √φ, where it tends to 2.
        // The second half of the curve mirrors the first.
        let steps = 4096
        let dw = (Double.pi / 2).squareRoot() / Double(steps)
        var paper = [0.0]
        var lift = [0.0]
        paper.reserveCapacity(steps + 1)
        lift.reserveCapacity(steps + 1)
        for i in 0..<steps {
            let w = (Double(i) + 0.5) * dw
            let root = sin(w * w).squareRoot()
            paper.append(paper[i] + 2 * w / root * dw)
            lift.append(lift[i] + 2 * w * root * dw)
        }
        let length = 2 * paper[steps]
        let top = 2 * lift[steps] / length

        let count = max(intervals, 2) / 2 * 2   // even: the middle is a sample
        var step = 0
        var half: [Sample] = []
        for i in 0...(count / 2) {
            let goal = Double(i) / Double(count) * length
            while step < steps - 1, paper[step + 1] < goal { step += 1 }
            let span = paper[step + 1] - paper[step]
            let part = min(max((goal - paper[step]) / span, 0), 1)
            let w = (Double(step) + part) * dw
            let angle = i == count / 2 ? Double.pi / 2 : w * w
            half.append(Sample(across: 2 * sin(angle).squareRoot() / length,
                               height: (lift[step] + part * (lift[step + 1] - lift[step])) / length,
                               angle: angle))
        }
        samples = half + half.dropLast().reversed().map {
            Sample(across: $0.across, height: top - $0.height, angle: .pi - $0.angle)
        }
    }

    /// The curve `s` (0…1) of the way along the paper in the bend.
    public func sample(at s: Double) -> Sample {
        let last = samples.count - 1
        let position = min(max(s, 0), 1) * Double(last)
        let i = min(Int(position), last - 1)
        let part = position - Double(i)
        let a = samples[i], b = samples[i + 1]
        return Sample(across: a.across + (b.across - a.across) * part,
                      height: a.height + (b.height - a.height) * part,
                      angle: a.angle + (b.angle - a.angle) * part)
    }

    /// How far along the bend a point of the paper is once it has been
    /// pulled back by `pull` (0…1, per unit of paper in the bend): the `s`
    /// with s − across(s) = pull.
    func position(pulledBy pull: Double) -> Double {
        let last = samples.count - 1
        func pulled(_ i: Int) -> Double { Double(i) / Double(last) - samples[i].across }
        guard pull > 0 else { return 0 }
        guard pull < 1 else { return 1 }
        var low = 0, high = last
        while high - low > 1 {
            let middle = (low + high) / 2
            if pulled(middle) <= pull { low = middle } else { high = middle }
        }
        let span = pulled(high) - pulled(low)
        let part = span > 0 ? (pull - pulled(low)) / span : 0
        return (Double(low) + part) / Double(last)
    }
}

/// The size of one sheet and how softly it bends.
public struct CurlSheet: Equatable, Sendable {
    /// Spine to outer edge.
    public var width: Double
    public var height: Double
    /// Paper in the bend while nothing squeezes it — the size of the roll.
    public var roll: Double
    /// Where the paper begins: at the spine (0), or further out when the
    /// page does not reach the edge it is bound at.
    public var margin: Double

    public init(width: Double, height: Double, roll: Double, margin: Double = 0) {
        self.width = width
        self.height = height
        self.roll = roll
        self.margin = margin
    }
}

/// Where a sheet is folded: flat up to the line `normal · p = offset`, then
/// `bend` of paper going round (`PaperBend`), and the rest lying upside
/// down over the flat part.
public struct PaperFold: Equatable, Sendable {
    /// Unit vector across the fold line, from the part still lying flat
    /// towards the lifted part.
    public var normal: SIMD2<Double>
    public var offset: Double
    /// Length of paper in the bend. 0 is a sharp crease.
    public var bend: Double

    /// Steepest fold line, as a slope against the spine (≈ 33°). Beyond it
    /// a page looks torn off rather than turned.
    static let steepestLean = 0.65
    /// Share of what is left of the turn that a leaning fold must leave for
    /// the bend, so that no pull of the finger creases the paper sharply.
    static let roomForBend = 0.7
    /// How close to the end of the sheet the finger counts, as a share of its
    /// height. Held right at a corner the spine would let the fold lean to
    /// the last, and the other corner would never come over.
    static let nearestHold = 0.1

    /// The fold of a sheet whose outer edge has been brought to `edge`
    /// (`width` = not turned … −`width` = turned over) at the height `hold`.
    ///
    /// `lean` tilts the fold line: positive brings the lower corner over
    /// first, negative the upper one. It is a wish. A sheet that has only
    /// started to lift cannot lean yet, or its far corner would be over in
    /// one jump. And the spine holds the sheet along its whole height, so
    /// the closer the sheet comes to lying flat on the other side, the less
    /// the fold can lean; and the bend tightens so that it never reaches
    /// past the spine. Both fall to 0 together, so a turn always ends with
    /// the sheet lying flat.
    public init(sheet: CurlSheet, edge: Double, hold: Double, lean: Double,
                curve: PaperBend = .standard) {
        let edge = min(max(edge, -sheet.width), sheet.width)
        let gone = sheet.width - edge
        let left = sheet.width + edge
        guard gone > 1e-9 else {
            self = .none(sheet)
            return
        }
        let hold = min(max(hold, 0), sheet.height)

        // The end of the sheet that comes over first: its corner may be
        // ahead of the finger by as much as the finger has pulled, and its
        // end of the spine must not lift.
        let toLeadingEnd = lean > 0 ? sheet.height - hold : hold
        let room = max(left * (1 - Self.roomForBend), left - sheet.roll) / 2
        let limit = min(Self.steepestLean,
                        min(gone, room) / max(toLeadingEnd, Self.nearestHold * sheet.height, 1e-9))
        let slope = limit > 1e-9 ? limit * tanh(lean / limit) : 0
        let length = (1 + slope * slope).squareRoot()
        normal = SIMD2(1, slope) / length

        // The point of the outer edge that is now at the finger came from
        // here, a straight pull of `pull` along the normal.
        let source = SIMD2(sheet.width, hold + slope * gone)
        let pull = gone * length

        // The bend may use as much paper as lies between the finger and the
        // spine's nearer end; less while the edge only starts to lift.
        let free = (left - 2 * abs(slope) * toLeadingEnd + slope * slope * gone) / length
        let started = min(pull / (sheet.roll / 2), 1)
        let wanted = sheet.roll * (started * (2 - started)).squareRoot()
        bend = Self.softMinimum(wanted, max(free, 0))

        // How much paper lies between the fold line and the finger's point.
        let lifted: Double
        if pull >= bend {
            lifted = (pull + bend) / 2
        } else {
            lifted = bend * curve.position(pulledBy: pull / bend)
        }
        offset = (source * normal).sum() - lifted
    }

    private init(normal: SIMD2<Double>, offset: Double, bend: Double) {
        self.normal = normal
        self.offset = offset
        self.bend = bend
    }

    /// A sheet that lies flat: the fold line is its outer edge.
    static func none(_ sheet: CurlSheet) -> PaperFold {
        PaperFold(normal: SIMD2(1, 0), offset: sheet.width, bend: 0)
    }

    /// The default lean for a sheet held at `hold` (0 top … 1 bottom): the
    /// nearer corner comes over first. Held in the middle, the lower one
    /// leads a little — an edge that stays exactly parallel to the spine
    /// looks like a rolling shutter.
    public static func lead(hold: Double) -> Double {
        let side = 2 * min(max(hold, 0), 1) - 1
        return 0.35 * side + 0.08 * (1 - side * side)
    }

    /// Paper past the fold line at `p`; ≤ 0 on the flat part.
    public func lifted(_ p: SIMD2<Double>) -> Double {
        (p * normal).sum() - offset
    }

    /// Where the sheet's point `p` is: its place over the page's plane and
    /// its height.
    public func place(_ p: SIMD2<Double>, curve: PaperBend = .standard) -> SIMD3<Double> {
        let t = lifted(p)
        guard t > 0 else { return SIMD3(p, 0) }
        guard t < bend else {
            return SIMD3(p - normal * (2 * t - bend), bend * curve.thickness)
        }
        let s = curve.sample(at: t / bend)
        return SIMD3(p - normal * (t - bend * s.across), bend * s.height)
    }

    /// Height of the folded-back paper over the page.
    public var height: Double { bend * PaperBend.standard.thickness }

    /// The sheet as a triangle strip: pairs of points on its border, joined
    /// by lines parallel to the fold. The paper is straight along such a
    /// line whatever its bend, so two points per line are exact; the lines
    /// are as close together in the bend as the curve's samples, and one
    /// passes through each corner, so the strip covers the sheet exactly.
    public func strip(of sheet: CurlSheet, curve: PaperBend = .standard) -> [SIMD2<Double>] {
        let corners = [SIMD2(sheet.margin, 0), SIMD2(sheet.width, 0),
                       SIMD2(sheet.margin, sheet.height), SIMD2(sheet.width, sheet.height)]
            .map { lifted($0) }
        guard let first = corners.min(), let last = corners.max(), last > first else { return [] }
        var lines = corners
        if bend > 0 {
            let count = curve.samples.count - 1
            for i in 0...count {
                let t = bend * Double(i) / Double(count)
                if t > first, t < last { lines.append(t) }
            }
        }
        lines.sort()

        // A line in the direction (−normal.y, normal.x); normal.x > 0, so
        // the pairs come in the same order all along the strip.
        var points: [SIMD2<Double>] = []
        points.reserveCapacity(2 * lines.count)
        var previous = -Double.infinity
        for t in lines where t - previous > 1e-7 {
            previous = t
            let middle = normal * (offset + t)
            var low = -middle.y / normal.x
            var high = (sheet.height - middle.y) / normal.x
            if abs(normal.y) > 1e-9 {
                let a = (middle.x - sheet.margin) / normal.y
                let b = (middle.x - sheet.width) / normal.y
                low = max(low, min(a, b))
                high = min(high, max(a, b))
            }
            if high < low { (low, high) = ((low + high) / 2, (low + high) / 2) }
            for w in [low, high] {
                let p = middle + SIMD2(-normal.y, normal.x) * w
                points.append(SIMD2(min(max(p.x, sheet.margin), sheet.width),
                                    min(max(p.y, 0), sheet.height)))
            }
        }
        return points
    }

    /// ≤ both, and smooth where they cross: the bend starts to tighten
    /// before it has to, so its size never jumps in speed.
    private static func softMinimum(_ a: Double, _ b: Double) -> Double {
        let low = min(a, b), high = max(a, b)
        guard low > 0, high > 0 else { return 0 }
        let ratio = low / high
        return low / (1 + ratio * ratio * ratio * ratio).squareRoot().squareRoot()
    }
}
