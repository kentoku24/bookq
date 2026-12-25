import BookqCore
import UIKit

@MainActor
protocol PagerDelegate: AnyObject {
    func pagerTappedMiddle()
    func pagerTurned(to leaf: Leaf, forward: Bool)
    /// Nothing lies further that way.
    func pagerHitEnd(forward: Bool)
    func pagerPulled(_ y: CGFloat, _ velocity: CGFloat, _ state: UIGestureRecognizer.State)
    func pagerZoomed(_ zoom: CGFloat)
    /// So far down a strip. `byHand`: the reader went there.
    func pagerLooked(_ depth: Double, byHand: Bool)
}

/// The strip of leaves, right to left, seen through a window just as wide as
/// the leaf being read.
///
/// Where the strip is going (`target`) changes the moment a finger lifts, so
/// no tap is ever lost or waits for an animation. What is seen catches up:
/// every turn adds its own critically damped spring on top of those still
/// under way. Springs are linear, so their sum moves exactly like one spring
/// chasing the target — and it runs in the render server, where a busy app
/// cannot make it stutter.
///
/// The window is what lets pages lie a hairline apart and still not show
/// beside each other at rest: around the leaf it is dark, always, and a new
/// page comes in at the edge of the old one. It widens and narrows with the
/// same springs.
@MainActor
final class PagerView: UIView, UIGestureRecognizerDelegate {
    weak var delegate: PagerDelegate?
    let session: ReadingSession
    private let pictures: Pictures
    private let previews: Previews

    /// Its coordinates start in the middle, so that its width can change
    /// without moving what is in it.
    private let window_ = UIView()
    private let strip = UIView()
    private var slots: [Int: FaceView] = [:]
    private var leaves: [Int: Leaf] = [:]
    /// Centre of each slot in the strip.
    private var x: [Int: CGFloat] = [:]
    private var target = 0
    private var spare: [FaceView] = []
    private var inFlight = 0
    private var flight = 0
    private var shownSize = CGSize.zero

    var tone: Tone { didSet { if tone != oldValue { refreshPictures(animated: true) } } }
    var zoom: CGFloat = 1
    /// The size of the other screen, if there is one.
    var other: CGSize?

    private let taps = TapStream()
    private let pan = PagePan()
    private enum Pull { case none, across, along }
    private var pull = Pull.none
    private var grabbed: CGFloat = 0
    /// Taps by another finger while one was slipping.
    private var late: [CGPoint] = []

    /// Seconds one turn takes, near enough.
    private static let omega = 28.0
    /// Less than a pixel is left to go by then.
    private static let flightTime = 10.5 / omega

    init(session: ReadingSession, pictures: Pictures, previews: Previews, tone: Tone) {
        self.session = session
        self.pictures = pictures
        self.previews = previews
        self.tone = tone
        super.init(frame: .zero)
        backgroundColor = .ink
        clipsToBounds = true
        window_.clipsToBounds = true
        addSubview(window_)
        strip.layer.anchorPoint = .zero
        window_.addSubview(strip)
        taps.handler = { [weak self] p in self?.tapped(p) }
        taps.isMuted = { [weak self] in self?.current?.isGliding == true }
        taps.slack = { [weak self] in self?.current?.isEnlarged == true ? 12 : TapStream.slip }
        pan.holdsBack = { [weak self] in self?.current?.isEnlarged != true }
        taps.delegate = self
        addGestureRecognizer(taps)
        pan.addTarget(self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.allowedScrollTypesMask = .continuous
        addGestureRecognizer(pan)
        pictures.onReady = { [weak self] key in self?.ready(key) }
        previews.changed.listen(self) { [weak self] in self?.refreshPictures(animated: false) }
    }

    required init?(coder: NSCoder) { fatalError() }

    var onIncrement: (() -> Void)?
    var onDecrement: (() -> Void)?
    var onActivate: (() -> Void)?
    override func accessibilityIncrement() { onIncrement?() }
    override func accessibilityDecrement() { onDecrement?() }
    override func accessibilityActivate() -> Bool { onActivate?(); return true }
    /// Three fingers, as in any book: leftward shows what lies to the right.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .right, .next: onIncrement?()
        case .left, .previous: onDecrement?()
        default: return false
        }
        UIAccessibility.post(notification: .pageScrolled, argument: accessibilityValue)
        return true
    }

    var current: FaceView? { slots[target] }
    var isMoving: Bool { inFlight > 0 || pull == .across }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != shownSize, bounds.width > 0 else { return }
        shownSize = bounds.size
        reset()
    }

    /// The dark around a page belongs to it: two fingers there enlarge it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, bounds.contains(point) else { return nil }
        return current?.scroll ?? self
    }

    // MARK: Slots

    /// Show the session's leaf, without movement.
    func reset() {
        guard bounds.width > 0 else { return }
        stopFlights()
        for v in slots.values { recycle(v) }
        slots = [:]
        leaves = [0: session.leaf]
        target = 0
        x = [0: 0]
        fill()
        place()
        refreshPictures(animated: false)
    }

    /// Go somewhere that is not one turn away: fade rather than run past
    /// everything in between.
    func jump() {
        guard window != nil, let picture = snapshotView(afterScreenUpdates: false) else { return reset() }
        addSubview(picture)
        reset()
        UIView.animate(withDuration: 0.22, delay: 0, options: .allowUserInteraction) { picture.alpha = 0 }
            completion: { _ in picture.removeFromSuperview() }
    }

    /// The leaves around the current one may have changed. `now`: show it on
    /// this one as well.
    func regroup(now asked: Bool) {
        guard bounds.width > 0 else { return }
        if leaves[target] != session.leaf { return reset() }
        for n in leaves.keys where n != target { leaves[n] = nil }
        if isMoving {
            regroupLater = true
            askedLater = askedLater || asked
            return
        }
        let now = slots[target]
        for (n, v) in slots where n != target { recycle(v); slots[n] = nil }
        // A page someone is looking at does not move for a finer margin, but
        // one that is out of shape has to be put right.
        if let now, let leaf = now.leaf, asked || !now.isSharp || now.isMisshapen(session) {
            now.show(leaf, session, zoom: zoom, depth: now.depth ?? session.depth(of: leaf))
        }
        fill()
        place()
        refreshPictures(animated: false)
    }
    private var regroupLater = false
    private var askedLater = false

    private func leaf(_ n: Int) -> Leaf? {
        if let l = leaves[n] { return l }
        let l = n > target ? leaf(n - 1).flatMap { session.leaf(after: $0) }
            : n < target ? leaf(n + 1).flatMap { session.leaf(before: $0) } : session.leaf
        leaves[n] = l
        return l
    }

    private func recycle(_ v: FaceView) {
        v.removeFromSuperview()
        if spare.count < 4 { spare.append(v) }
    }

    /// From the middle of one leaf to the middle of the next: a hairline
    /// between them.
    private func pitch(_ a: FaceView, _ b: FaceView) -> CGFloat {
        let px = 1 / max(traitCollection.displayScale, 1)
        return ((a.shownWidth + b.shownWidth) / 2 / px).rounded(.up) * px + px
    }

    /// Have the leaves around the target ready, and put each beside the last.
    private func fill() {
        for n in [target, target + 1, target - 1, target + 2] {
            guard let l = leaf(n) else { continue }
            if let v = slots[n] {
                // The pages were paired anew since this was put here.
                guard v.leaf != l, n == target || !isMoving else { continue }
                recycle(v)
            }
            let v = spare.popLast() ?? FaceView(frame: bounds)
            v.bounds = bounds
            v.scroll.frame = v.bounds
            v.other = other
            v.show(l, session, zoom: zoom, fromEnd: n < target, depth: n == target ? session.depth(of: l) : nil)
            v.onLook = { [weak self, weak v] byHand in if let self, let v, v === current { looked(v, byHand) } }
            v.onZoom = { [weak self, weak v] z in if let v { self?.zoomed(v, z) } }
            v.onWidth = { [weak self, weak v] in if let self, v === current, !isMoving { windowWidth = v!.shownWidth } }
            v.onPinch = { [weak self] in
                guard let self else { return }
                // Two fingers are at work. What one of them did so far, or
                // does after the other has left, turns nothing.
                taps.forget()
                pan.isEnabled = false
                pan.isEnabled = true
            }
            slots[n] = v
            strip.addSubview(v)
        }
        let order = slots.keys.sorted()
        guard let anchor = order.contains(target) ? target : order.first else { return }
        if x[anchor] == nil { x[anchor] = 0 }
        for n in order where n > anchor {
            guard let a = slots[n - 1], let b = slots[n], let from = x[n - 1] else { break }
            x[n] = from - pitch(a, b)
        }
        for n in order.reversed() where n < anchor {
            guard let a = slots[n], let b = slots[n + 1], let from = x[n + 1] else { break }
            x[n] = from + pitch(a, b)
        }
        for (n, v) in slots {
            v.center = CGPoint(x: x[n] ?? 0, y: bounds.midY)
            // While it grows under two fingers it covers its neighbours.
            v.layer.zPosition = n == target ? 1 : 0
        }
    }

    /// Where the strip rests: the target in the middle.
    private var home: CGFloat { -(x[target] ?? 0) }

    private var stripX: CGFloat {
        get { strip.layer.position.x }
        set { still { strip.layer.position.x = newValue } }
    }

    private var windowWidth: CGFloat {
        get { window_.bounds.width }
        set {
            still {
                window_.center = CGPoint(x: bounds.midX, y: bounds.midY)
                window_.bounds = CGRect(x: -newValue / 2, y: 0, width: newValue, height: bounds.height)
            }
        }
    }

    private func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    private func place() {
        stripX = home
        windowWidth = current?.shownWidth ?? bounds.width
    }

    /// Slots no longer near what is or will be on screen.
    private func trim() {
        for (n, v) in slots where n < target - 1 || n > target + 2 {
            recycle(v)
            slots[n] = nil
        }
        for n in leaves.keys where n < target - 2 || n > target + 4 { leaves[n] = nil }
        // Keep the numbers small; the strip would otherwise walk off forever.
        let shift = x[target] ?? 0
        x = x.filter { slots[$0.key] != nil }.mapValues { $0 - shift }
    }

    /// Hold no more than what is on screen and beside it.
    func slim() {
        guard !isClosed else { return }
        spare = []
        if !isMoving, let v = slots.removeValue(forKey: target + 2) { v.removeFromSuperview() }
        Renderer.forgetStrips()
        pictures.want([target, target + 1, target - 1].flatMap { slots[$0]?.keys(tone: tone, sharpness: sharpness($0)) ?? [] })
    }

    /// The book is closed; what is on screen is only leaving it.
    func close() {
        isClosed = true
        pictures.want([])
        Renderer.forgetStrips()
    }
    private var isClosed = false

    // MARK: Turning

    /// Turn one leaf, or go on within an enlarged one.
    func advance(_ forward: Bool) {
        // Told at once: a voice may be about to read out where this led.
        if let v = current, v.step(forward ? 1 : -1) { return tell(v, true) }
        turn(forward)
    }

    private func turn(_ forward: Bool, velocity: CGFloat = 0) {
        guard let next = leaf(target + (forward ? 1 : -1)) else {
            if pull == .across { fly(velocity) } else { nudge(forward) }
            delegate?.pagerHitEnd(forward: forward)
            return
        }
        PerfMonitor.shared?.turnBegan()
        session.turned(to: next, forward: forward)
        move(forward, velocity)
        delegate?.pagerTurned(to: next, forward: forward)
        if let v = current { PerfMonitor.shared?.turning(to: v) }
    }

    /// Show the turn that was made on the other screen.
    func follow(forward: Bool) {
        guard bounds.width > 0 else { return }
        if leaf(target + (forward ? 1 : -1)) != session.leaf { return reset() }
        move(forward, 0)
    }

    private func move(_ forward: Bool, _ velocity: CGFloat) {
        target += forward ? 1 : -1
        // Someone who drums never lets the strip come to rest. What is seen
        // is two or three leaves behind at most.
        for (n, v) in slots where abs(n - target) > 5 {
            recycle(v)
            slots[n] = nil
        }
        fill()
        fly(velocity)
        refreshPictures(animated: false)
    }

    /// Set out for the target from wherever the strip is.
    private func fly(_ velocity: CGFloat) {
        let from = stripX, width = windowWidth
        place()
        spring(strip.layer, "position.x", from - home, velocity)
        let wider = width - windowWidth
        if abs(wider) > 0.1 {
            spring(window_.layer, "bounds.size.width", wider)
            spring(window_.layer, "bounds.origin.x", -wider / 2)
        }
    }

    /// Add one spring that starts `off` points away and ends at rest.
    private func spring(_ layer: CALayer, _ key: String, _ off: CGFloat, _ velocity: CGFloat = 0) {
        let a = CASpringAnimation(keyPath: key)
        a.isAdditive = true
        a.mass = 1
        a.stiffness = Self.omega * Self.omega
        a.damping = 2 * Self.omega
        a.fromValue = off
        a.toValue = 0
        // Core Animation counts velocity in units of the distance to go. More
        // than this would swing past the page.
        if off != 0 { a.initialVelocity = min(max(-Double(velocity / off), 0), Self.omega) }
        a.duration = UIAccessibility.isReduceMotionEnabled ? 0.001 : Self.flightTime
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        inFlight += 1
        let id = flight
        a.delegate = AnimationEnd { [weak self] in self?.landed(id) }
        layer.add(a, forKey: nil)
    }

    /// There is nothing that way: say so with a small push.
    private func nudge(_ forward: Bool) {
        let a = CAKeyframeAnimation(keyPath: "position.x")
        a.isAdditive = true
        a.values = [0, forward ? 14 : -14, 0]
        a.keyTimes = [0, 0.35, 1]
        a.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        a.duration = 0.28
        strip.layer.add(a, forKey: "nudge")
    }

    private func landed(_ id: Int) {
        guard id == flight else { return }
        inFlight -= 1
        guard inFlight == 0, pull != .across else { return }
        settle()
    }

    private func settle() {
        if regroupLater {
            regroupLater = false
            regroup(now: askedLater)
            askedLater = false
        }
        trim()
        // Neighbours wait at the end that is reached first.
        if zoom > 1 { for (n, v) in slots where n != target { v.setZoom(zoom, fromEnd: n < target) } }
        fill()
        place()
        refreshPictures(animated: true)
        if delegate != nil, let v = current, let depth = v.depth, let l = v.leaf { session.sank(to: depth, in: l) }
        PerfMonitor.shared?.settled()
    }

    private func looked(_ v: FaceView, _ byHand: Bool) {
        refreshPictures(animated: true)
        tell(v, byHand)
    }

    private func tell(_ v: FaceView, _ byHand: Bool) {
        // The other screen only follows.
        guard let delegate, let depth = v.depth, let l = v.leaf else { return }
        session.sank(to: depth, in: l)
        delegate.pagerLooked(depth, byHand: byHand)
    }

    private func stopFlights() {
        flight += 1
        inFlight = 0
        strip.layer.removeAllAnimations()
        window_.layer.removeAllAnimations()
    }

    // MARK: Pictures

    /// The face being read may be enlarged; its neighbours will be too, by
    /// the time they are reached.
    private func sharpness(_ n: Int) -> CGFloat { abs(n - target) <= 1 ? zoom : 1 }

    func refreshPictures(animated: Bool) {
        guard !isClosed else { return }
        var keys: [Pictures.Key] = []
        for n in [target, target + 1, target - 1, target + 2] {
            guard let v = slots[n] else { continue }
            keys += v.keys(tone: tone, sharpness: sharpness(n))
        }
        pictures.want(keys)
        if !slots.values.contains(where: \.isStrip) { Renderer.forgetStrips() }
        previews.prepare(session.nearby(), tone: tone)
        for (n, v) in slots {
            v.update(pictures, previews, tone: tone, sharpness: sharpness(n), animated: animated && n == target)
        }
    }

    private func ready(_ key: Pictures.Key) {
        for (n, v) in slots {
            v.update(pictures, previews, tone: tone, sharpness: sharpness(n), animated: n == target && inFlight == 0)
        }
    }

    private func zoomed(_ v: FaceView, _ z: CGFloat) {
        guard v === current else { return }
        zoom = z
        delegate?.pagerZoomed(z)
        guard !isMoving else { return }
        for (n, other) in slots where n != target { other.setZoom(z, fromEnd: n < target) }
        fill()
        place()
        refreshPictures(animated: true)
    }

    // MARK: Fingers

    private func tapped(_ p: CGPoint) {
        if pull != .none {
            if isSlip { late.append(p) }
            return
        }
        guard current?.scroll.isZooming != true else { return }
        let at = p.x / max(bounds.width, 1)
        if at < 0.44 {
            advance(true)
        } else if at < 0.66 {
            delegate?.pagerTappedMiddle()
        } else {
            advance(false)
        }
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan else { return true }
        guard current?.scroll.isZooming != true else { return false }
        let v = pan.velocity(in: self)
        guard let c = current, c.isEnlarged else { return true }
        // Enlarged, a finger moves the page; at its edge it turns it.
        return abs(v.x) > abs(v.y) * 1.4 && c.isAtEdge(movingRight: v.x > 0)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if g === taps || other === taps { return true }
        // A second finger that lands a moment later still means a pinch.
        return g === pan && other is UIPinchGestureRecognizer && (pull == .none || isSlip)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        g === pan && other is UIPanGestureRecognizer && other.view is UIScrollView
    }

    /// So far the finger has hardly moved.
    private var isSlip: Bool {
        let t = pan.travel
        return hypot(t.x, t.y) < TapStream.slip + 4
    }

    @objc private func panned() {
        switch pan.state {
        case .began:
            let t = pan.travel, v = pan.velocity(in: self)
            taps.forget(near: pan.location(in: self))
            late = []
            // The speed is not known yet when the first moves were held back.
            pull = abs(t.x) + abs(v.x) * 0.02 > abs(t.y) + abs(v.y) * 0.02 ? .across : .along
            if pull == .across {
                // Take hold of the strip where it is.
                grabbed = strip.layer.presentation()?.position.x ?? stripX
                stopFlights()
                drag(0)
            }
            fallthrough
        case .changed:
            if pull == .across { drag(pan.translation(in: self).x) } else { along() }
        case .ended, .cancelled, .failed:
            guard pull != .none else { return }
            let was = pull, v = pan.velocity(in: self), t = pan.travel
            // A thumb that slid a little while tapping.
            let tap = pan.state == .ended && isSlip && pan.age.map { $0 < 0.45 } == true && hypot(v.x, v.y) < 400
            if was == .across {
                tap ? fly(0) : release(v.x)
            } else {
                delegate?.pagerPulled(tap ? 0 : t.y, tap ? 0 : v.y, tap ? .cancelled : pan.state)
            }
            pull = .none
            if tap {
                let p = pan.location(in: self)
                tapped(CGPoint(x: p.x - t.x, y: p.y - t.y))
            }
            let more = late
            late = []
            for p in more { tapped(p) }
        default: break
        }
    }

    private func along() {
        delegate?.pagerPulled(pan.translation(in: self).y, pan.velocity(in: self).y, pan.state)
    }

    /// The way to the leaf on that side; nil when there is none.
    private func way(_ forward: Bool) -> CGFloat? {
        let n = target + (forward ? 1 : -1)
        guard slots[n] != nil, let a = x[target], let b = x[n] else { return nil }
        return a - b
    }

    private func drag(_ dx: CGFloat) {
        var off = grabbed + dx - home
        if let way = way(off > 0) {
            // One leaf at a time, however far the finger goes.
            let most = max(abs(way), abs(grabbed - home))
            off = min(max(off, -most), most)
            let k = min(abs(off / way), 1)
            let from = current?.shownWidth ?? 0, to = slots[target + (off > 0 ? 1 : -1)]?.shownWidth ?? from
            windowWidth = from + (to - from) * k
        } else {
            // Nothing there: the strip gives a little and pulls back.
            off *= 0.25
        }
        stripX = home + off
    }

    private func release(_ velocity: CGFloat) {
        // Where the finger would have carried it. The strip may still have
        // been on its way when it was taken hold of; that says nothing about
        // where this finger wants to go.
        let moved = pan.travel.x
        let thrown = moved + velocity * 0.12
        let far = abs(way(thrown > 0) ?? bounds.width) * 0.32
        // A flick counts however short it is. Too short to tell its speed
        // well, it is one by being over so soon.
        let quick = pan.age.map { $0 < 0.35 } == true
        let flicked = abs(velocity) > 300 || quick, back = velocity * moved < 0 && abs(velocity) > 150
        if pan.state == .ended, abs(thrown) > far || flicked, !back, (thrown > 0) == (moved > 0) {
            turn(thrown > 0, velocity: velocity)
        } else {
            fly(velocity)
        }
    }
}

/// Reports every finger that touches and lifts without moving, on its own.
///
/// Two thumbs drumming overlap: the second is down before the first is up. A
/// tap recognizer takes that for a two-finger touch and drops both.
final class TapStream: UIGestureRecognizer {
    /// How far a thumb may slide while it taps.
    static let slip: CGFloat = 20
    var handler: ((CGPoint) -> Void)?
    var slack: () -> CGFloat = { TapStream.slip }
    /// A finger landing now means something else.
    var isMuted: () -> Bool = { false }
    /// `glass`: where on the screen; the page may move under the finger.
    private var down: [UITouch: (at: CGPoint, glass: CGPoint, time: TimeInterval)] = [:]

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !isMuted() else { return }
        for t in touches { down[t] = (t.location(in: view), t.location(in: nil), t.timestamp) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for t in touches {
            guard let d = down[t] else { continue }
            let p = t.location(in: nil)
            if hypot(p.x - d.glass.x, p.y - d.glass.y) > slack() { down[t] = nil }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for t in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard let d = down.removeValue(forKey: t), t.timestamp - d.time < 0.6 else { continue }
            handler?(d.at)
        }
        if down.isEmpty { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for t in touches { down[t] = nil }
        if down.isEmpty { state = .failed }
    }

    /// The fingers on the glass turned out to be doing something else.
    func forget() { down = [:] }

    /// The finger here did.
    func forget(near p: CGPoint) {
        for t in down.keys {
            let q = t.location(in: view)
            if hypot(p.x - q.x, p.y - q.y) < 4 { down[t] = nil }
        }
    }

    override func reset() { down = [:] }
}

/// A drag that waits a moment before it takes a quick, short slide for one.
final class PagePan: UIPanGestureRecognizer {
    var holdsBack: () -> Bool = { true }
    private var down: (touch: UITouch, at: CGPoint, time: TimeInterval)?

    /// How far the finger is from where it landed on the glass, wherever the
    /// page has gone in the meantime.
    var travel: CGPoint {
        guard let d = down else { return translation(in: view) }
        let p = d.touch.location(in: nil)
        return CGPoint(x: p.x - d.at.x, y: p.y - d.at.y)
    }

    /// Seconds since the finger landed; nil when there is none (a trackpad).
    var age: TimeInterval? { down.map { ProcessInfo.processInfo.systemUptime - $0.time } }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if down == nil, let t = touches.first { down = (t, t.location(in: nil), t.timestamp) }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible, holdsBack(), let d = down, touches.contains(d.touch), d.touch.timestamp - d.time < 0.15 {
            let p = d.touch.location(in: nil)
            if hypot(p.x - d.at.x, p.y - d.at.y) < TapStream.slip { return }
        }
        super.touchesMoved(touches, with: event)
    }

    override func reset() {
        super.reset()
        down = nil
    }
}

private final class AnimationEnd: NSObject, CAAnimationDelegate {
    let done: () -> Void
    init(_ done: @escaping () -> Void) { self.done = done }
    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) { done() }
}
