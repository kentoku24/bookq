import Foundation

// Which sheets of the open book are in the air, and how they move (iOS
// reader, spec 2026-12-25-ios-page-curl). No geometry: a sheet is `turned`
// 0…1 of the way over, and `PaperFold` and `LeafLayout` say what that looks
// like. Pure state, so `swift test` pins every way turns can overlap.

/// One sheet between two spreads.
///
/// `turned` is the angle the sheet has swung round the spine, as a share of
/// the half turn, so its outer edge is at `cos(π · turned)` of its width:
/// a sheet moving at a steady rate leaves slowly, sweeps over the middle and
/// comes down slowly, as one held by its spine does.
public struct CurlLeaf: Equatable, Sendable {
    /// The spread in front of the sheet and the one behind it. A turn over
    /// one spread has `high == low + 1`; a far jump is one sheet too.
    public let low: Int
    public let high: Int
    /// 0 = lying on `low`'s side … 1 = turned over.
    public internal(set) var turned: Double
    /// d(turned)/dt, per second.
    public internal(set) var speed: Double = 0
    /// 0 or 1: the side it is falling to when nobody holds it.
    public internal(set) var goal: Double
    /// Seconds it still waits before it leaves (sheets turned together
    /// leave one after the other).
    public internal(set) var wait: Double = 0
    /// Under the finger.
    public internal(set) var isHeld = false
    /// Where on its height the sheet is held (0 top … 1 bottom).
    public internal(set) var hold: Double
    /// Lean of the fold on top of `PaperFold.lead(hold:)`, from the finger
    /// moving up or down; falls off once the sheet is let go.
    public internal(set) var lean: Double = 0

    /// Outer edge as a share of the width: 1 not turned … −1 turned over.
    public var edge: Double { cos(.pi * turned) }

    /// Share of the edge's way from one side to the other (0…1).
    public var travel: Double { Self.travel(turned: turned) }

    static func travel(turned: Double) -> Double { (1 - cos(.pi * turned)) / 2 }

    static func turned(travel: Double) -> Double {
        acos(1 - 2 * min(max(travel, 0), 1)) / .pi
    }
}

/// The sheets in the air, from the one furthest over to the one that has
/// just left. Always one unbroken run: each sheet's `high` is the next
/// one's `low`, and none is less far over than the one after it.
public struct CurlBook: Sendable {
    // MARK: Tuning

    /// Pull of the spring that lets a sheet fall to its side (rad/s).
    /// Critically damped, like the strip's (`PagerSpring`): a tap's turn is
    /// over the middle after 0.12 s and lies flat after 0.4 s.
    public static let omega = 12.5
    /// A sheet that is sent off does not start from rest (turns per
    /// second), and is this far (s) into its turn already: the tap must show
    /// on the very frame that answers it.
    static let tapSpeed = 2.0
    static let headStart = 1.0 / 60
    /// Time between two sheets, so that they are seen as two…
    static let stagger = 0.07
    /// …and how far over a sheet is by then.
    static let staggerTurn = 0.22
    /// Air between two sheets in the middle of their way, in turns.
    static let air = 0.05
    /// Turns over more spreads than this are one sheet.
    public static let maxSteps = 2
    /// More sheets than this in the air and the first ones land at once.
    static let maxLeaves = 6
    /// A sheet that others wait for falls faster.
    static let hurry = 1.8
    /// Lands when it is this close to its side: the paper is then 0.0002 of
    /// its width away, a tenth of a point, and the last step no longer shows.
    static let restDistance = 0.006
    static let restSpeed = 0.4
    /// How long the lean of a released sheet lasts (time constant, s).
    static let leanDecay = 0.12
    /// Fastest a finger can throw a sheet (turns per second).
    static let maxSpeed = 14.0

    // MARK: State

    public let count: Int
    /// Spreads that can only be on one sheet at a time: a single page
    /// between two double spreads is the back of the sheet that turns to it
    /// and the front of the one that turns away from it.
    public let shared: Set<Int>
    public private(set) var leaves: [CurlLeaf] = []
    /// The spread that lies open when every sheet has come down.
    public private(set) var target: Int
    /// The spread that lay open when the sheets of now left.
    private var resting: Int

    public init(count: Int, at spread: Int, shared: Set<Int> = []) {
        self.count = count
        self.shared = shared
        target = spread
        resting = spread
    }

    /// Nothing in the air and nothing waiting to leave.
    public var isResting: Bool { leaves.isEmpty && resting == target }

    /// The spread most of the open book shows: `target`, unless the finger
    /// has carried a sheet past the middle.
    public var facing: Int {
        guard let leaf = leaves.first(where: \.isHeld) else { return target }
        return leaf.turned >= 0.5 ? leaf.high : leaf.low
    }

    // MARK: Turning by itself

    /// Turn to `spread`: sheets already in the air that lie on the way keep
    /// going (or come back), and new ones leave for the rest of it. `hold`
    /// is where on the page the turn was asked for, for the look of the
    /// fold. A sheet under the finger is let go.
    public mutating func turn(to spread: Int, hold: Double) {
        guard (0..<count).contains(spread) else { return }
        if let i = leaves.firstIndex(where: \.isHeld) { leaves[i].isHeld = false }
        // The middle of a far jump is not on any sheet: land it first.
        if leaves.contains(where: { $0.low < spread && spread < $0.high }) { land() }
        target = spread
        settleGoals()
        fill(hold: hold)
    }

    /// Every sheet comes down now, on the side it was falling to.
    public mutating func land() {
        leaves.removeAll()
        resting = target
    }

    /// Send off the sheets that are still missing between the ones in the
    /// air and `target`, as far as `shared` allows.
    private mutating func fill(hold: Double) {
        while true {
            let last = leaves.last?.high ?? resting
            let first = leaves.first?.low ?? resting
            if last < target, leaves.isEmpty || !shared.contains(last) {
                let high = target - last > Self.maxSteps ? target : last + 1
                var leaf = CurlLeaf(low: last, high: high, turned: 0, goal: 1, hold: hold)
                sendOff(&leaf, after: leaves.last.map { ($0.turned, $0.wait) })
                leaves.append(leaf)
            } else if first > target, leaves.isEmpty || !shared.contains(first) {
                let low = first - target > Self.maxSteps ? target : first - 1
                var leaf = CurlLeaf(low: low, high: first, turned: 1, goal: 0, hold: hold)
                sendOff(&leaf, after: leaves.first.map { (1 - $0.turned, $0.wait) })
                leaves.insert(leaf, at: 0)
            } else {
                break
            }
        }
        while leaves.count > Self.maxLeaves {
            // The run's older end, the one the new sheets did not join.
            if leaves[0].goal == 1 { leaves.removeFirst() } else { leaves.removeLast() }
        }
    }

    /// Gives a new sheet its start: at once, or a moment after the sheet
    /// ahead of it (`gone` of its turn made, `wait` still to wait) if that
    /// one has hardly left itself. Never later than one such moment: the
    /// waits of a held key's sheets would add up until no sheet left at all.
    private func sendOff(_ leaf: inout CurlLeaf, after ahead: (gone: Double, wait: Double)?) {
        let direction = leaf.goal == 1 ? 1.0 : -1.0
        leaf.speed = direction * Self.tapSpeed
        if let ahead {
            leaf.wait = min(ahead.wait + Self.stagger * max(1 - ahead.gone / Self.staggerTurn, 0),
                            Self.stagger)
        }
        guard leaf.wait == 0 else { return }
        let next = PagerSpring.step(.init(displacement: leaf.turned - leaf.goal, velocity: leaf.speed),
                                    dt: Self.headStart, omega: Self.omega)
        leaf.turned = leaf.goal + next.displacement
        leaf.speed = next.velocity
    }

    private mutating func settleGoals() {
        for i in leaves.indices { leaves[i].goal = leaves[i].high <= target ? 1 : 0 }
    }

    // MARK: Under the finger

    /// Take hold of the sheet a drag forward (or back) turns: the one that
    /// is in the air next to `target` on that side — caught mid-flight — or
    /// a new one lifted off the page. nil at either end of the book.
    public mutating func grab(forward: Bool, hold: Double) -> CurlLeaf? {
        guard !leaves.contains(where: \.isHeld) else { return nil }
        let index: Int
        if let i = leaves.firstIndex(where: { forward ? $0.low == target : $0.high == target }) {
            index = i
        } else {
            guard forward ? target + 1 < count : target > 0 else { return nil }
            // The page about to be lifted is still coming down with the
            // sheet before it, or that one has yet to leave: it is down now.
            let joins = forward ? leaves.last?.high == target : leaves.first?.low == target
            if leaves.isEmpty || !joins || shared.contains(target) { land() }
            if forward {
                leaves.append(CurlLeaf(low: target, high: target + 1, turned: 0, goal: 0, hold: hold))
                index = leaves.count - 1
            } else {
                leaves.insert(CurlLeaf(low: target - 1, high: target, turned: 1, goal: 1, hold: hold),
                              at: 0)
                index = 0
            }
        }
        leaves[index].isHeld = true
        leaves[index].speed = 0
        leaves[index].wait = 0
        return leaves[index]
    }

    /// The finger has brought the held sheet to `turned`.
    public mutating func drag(turned: Double, hold: Double, lean: Double) {
        guard let i = leaves.firstIndex(where: \.isHeld) else { return }
        leaves[i].turned = min(max(turned, 0), 1)
        leaves[i].hold = min(max(hold, 0), 1)
        leaves[i].lean = lean
        keepOrder()
    }

    /// Let go of the held sheet with the finger's `speed` (turns per
    /// second). `commit`: +1 turns it over, −1 lays it back, nil leaves it
    /// to fall to the side it was falling to when it was taken.
    public mutating func release(commit: Int?, speed: Double) {
        guard let i = leaves.firstIndex(where: \.isHeld) else { return }
        leaves[i].isHeld = false
        leaves[i].speed = min(max(speed, -Self.maxSpeed), Self.maxSpeed)
        if let commit {
            target = commit > 0 ? leaves[i].high : leaves[i].low
        }
        settleGoals()
    }

    // MARK: Time

    /// Advance every sheet that nobody holds by `dt` seconds. True when this
    /// step brought the last one down.
    public mutating func step(_ dt: Double) -> Bool {
        guard !isResting, dt.isFinite, dt > 0 else { return false }
        let dt = min(dt, PagerSpring.maxFrameInterval)
        let waiting = (leaves.last?.high ?? resting) < target
            || (leaves.first?.low ?? resting) > target
        let omega = Self.omega * (waiting ? Self.hurry : 1)
        for i in leaves.indices where !leaves[i].isHeld {
            leaves[i].lean *= exp(-dt / Self.leanDecay)
            guard leaves[i].wait <= dt else {
                leaves[i].wait -= dt
                continue
            }
            let run = dt - leaves[i].wait
            leaves[i].wait = 0
            let goal = leaves[i].goal
            let next = PagerSpring.step(.init(displacement: leaves[i].turned - goal,
                                              velocity: leaves[i].speed),
                                        dt: run, omega: omega)
            // Paper stops at the page: a sheet thrown harder than the spring
            // can brake lies down, it does not swing back.
            let crossed = goal == 1 ? next.displacement >= 0 : next.displacement <= 0
            let near = abs(next.displacement) < Self.restDistance && abs(next.velocity) < Self.restSpeed
            leaves[i].turned = crossed || near ? goal : min(max(goal + next.displacement, 0), 1)
            leaves[i].speed = crossed || near ? 0 : next.velocity
        }
        keepOrder()
        removeLanded()
        if leaves.isEmpty, resting != target { fill(hold: lastHold) }
        return isResting
    }

    /// Where the last sheet that came down was held: a sheet that had to
    /// wait for it leaves the same way.
    private var lastHold = 0.5

    /// No sheet passes the one ahead of it, nor sticks to it while both are
    /// up. A faster one pushes it along; the finger's sheet always wins.
    private mutating func keepOrder() {
        guard leaves.count > 1 else { return }
        for i in stride(from: leaves.count - 2, through: 0, by: -1) {
            let ahead = min(leaves[i + 1].turned + Self.air * sin(.pi * leaves[i + 1].turned), 1)
            guard leaves[i].turned < ahead, !leaves[i].isHeld,
                  leaves[i].goal == 1 || leaves[i + 1].isHeld else { continue }
            leaves[i].turned = ahead
            leaves[i].speed = max(leaves[i].speed, leaves[i + 1].speed)
        }
        for i in 0..<(leaves.count - 1) {
            let behind = max(leaves[i].turned - Self.air * sin(.pi * leaves[i].turned), 0)
            guard leaves[i + 1].turned > behind, !leaves[i + 1].isHeld,
                  leaves[i + 1].goal == 0 || leaves[i].isHeld || leaves[i + 1].turned > leaves[i].turned
            else { continue }
            leaves[i + 1].turned = behind
            leaves[i + 1].speed = min(leaves[i + 1].speed, leaves[i].speed)
        }
    }

    private mutating func removeLanded() {
        while let leaf = leaves.first, !leaf.isHeld, leaf.goal == 1, leaf.turned == 1 {
            resting = leaf.high
            lastHold = leaf.hold
            leaves.removeFirst()
        }
        while let leaf = leaves.last, !leaf.isHeld, leaf.goal == 0, leaf.turned == 0 {
            resting = leaf.low
            lastHold = leaf.hold
            leaves.removeLast()
        }
    }
}

/// Where a sheet's outer edge is on its way over, measured along the turn
/// (growing the way the pages go).
public struct CurlPath: Equatable, Sendable {
    public let start: Double
    public let end: Double
    /// How much wider the sheet is at the end: the page on its back may be
    /// shown larger or smaller than the one on its front.
    public let widening: Double

    /// With a page much wider than the one on its other side the edge would
    /// overshoot and come back. The way then widens less than the sheet does:
    /// it leads on at every point, and the finger is a little off the edge.
    public init(start: Double, end: Double, widening: Double = 0) {
        self.start = start
        self.end = end
        let most = max(end - start, 0) / 3
        self.widening = min(max(widening, -most), most)
    }

    // The spine and the width go over evenly with the travel f, and the edge
    // is at spine − (1 − 2f) · width: start + b·f + 2·widening·f².
    private var slope: Double { max(end - start - 2 * widening, 1e-6) }

    /// Edge of a sheet that has made `travel` (0…1) of its way.
    public func edge(travel f: Double) -> Double {
        start + slope * f + 2 * widening * f * f
    }

    public func travel(edge x: Double) -> Double {
        let gone = min(max(x, min(start, end)), max(start, end)) - start
        let root = max(slope * slope + 8 * widening * gone, 0).squareRoot()
        return min(max(2 * gone / (slope + root), 0), 1)
    }
}

/// How a finger carries a sheet along its `CurlPath`.
///
/// The finger can take the sheet anywhere on the page, not only at its
/// edge. The edge then catches up as the finger moves on, faster than the
/// finger but never against it, until the finger is holding the edge.
/// Everything depends on where the finger is, not on how it got there: going
/// back the same way undoes the turn exactly.
public struct CurlGrab: Equatable, Sendable {
    /// Travel over which the edge catches up, as a share of the distance
    /// between them: the edge moves at most 3× as fast as the finger.
    static let catchUp = 0.75

    private let finger: Double
    private let offset: Double
    private let path: CurlPath

    /// The finger at `finger` takes a sheet that is `turned` of the way over.
    public init(finger: Double, turned: Double, path: CurlPath) {
        self.finger = finger
        self.path = path
        offset = path.edge(travel: CurlLeaf.travel(turned: turned)) - finger
    }

    /// `turned` of the sheet with the finger at `x`.
    public func turned(finger x: Double) -> Double {
        CurlLeaf.turned(travel: path.travel(edge: edge(finger: x)))
    }

    /// Whether the finger has gone back past where a sheet at rest was
    /// lifted (`forward`: one lifted to turn on), so the sheet lies flat
    /// again and the other one is meant.
    public func isBack(finger x: Double, forward: Bool) -> Bool {
        let edge = edge(finger: x)
        return forward ? edge < path.start : edge > path.end
    }

    /// How fast the sheet turns while the finger moves at `speed` (pt/s).
    public func speed(finger x: Double, speed: Double) -> Double {
        // Over the finger's next hundredth of a second: near its two sides
        // a sheet turns through a large angle for no travel of its edge.
        let dt = 0.01
        return (turned(finger: x + speed * dt) - turned(finger: x)) / dt
    }

    private func edge(finger x: Double) -> Double {
        let span = abs(offset) * Self.catchUp
        guard span > 0 else { return x }
        // The edge is behind the finger (offset < 0): it catches up while
        // the finger moves on, and keeps its distance on the way back.
        let gone = min(max((offset < 0 ? x - finger : finger - x) / span, 0), 1)
        return x + offset * (1 - gone * gone * (3 - 2 * gone))
    }
}
