import BookqCore
import UIKit

@MainActor
protocol PagerDelegate: AnyObject {
    /// The screen was dark: the touch only woke it.
    func pagerShouldIgnoreTap() -> Bool
    func pagerDidTouch()
    func pagerTappedMiddle()
    func pagerTurned(to leaf: Leaf, forward: Bool)
    /// Nothing lies further that way.
    func pagerHitEnd(forward: Bool)
    func pagerPulled(_ y: CGFloat, _ velocity: CGFloat, _ state: UIGestureRecognizer.State)
    func pagerZoomed(_ zoom: CGFloat)
}

/// The strip of leaves, right to left.
///
/// Where the strip is going (`target`) changes the moment a finger lifts, so
/// no tap is ever lost or waits for an animation. What is seen catches up:
/// every turn adds its own critically damped spring on top of those still
/// under way. Springs are linear, so their sum moves exactly like one spring
/// chasing the target — and it runs in the render server, where a busy app
/// cannot make it stutter.
@MainActor
final class PagerView: UIView, UIGestureRecognizerDelegate {
    enum Style: String { case strip, tight, sheet }

    weak var delegate: PagerDelegate?
    let session: ReadingSession
    private let pictures: Pictures
    private let previews: Previews
    private let style: Style

    private let strip = UIView()
    private var slots: [Int: FaceView] = [:]
    private var leaves: [Int: Leaf] = [:]
    /// Centre of each slot in the strip.
    private var x: [Int: CGFloat] = [:]
    private var target = 0
    private var spare: [FaceView] = []
    private var inFlight = 0
    private var flight = 0

    var tone: Tone { didSet { if tone != oldValue { refreshPictures(animated: true) } } }
    var zoom: CGFloat = 1

    private let taps = TapStream()
    private let pan = UIPanGestureRecognizer()
    private enum Pull { case none, across, along }
    private var pull = Pull.none
    private var grabbed: CGFloat = 0

    private static let response = 0.32
    private static let omega = 2 * Double.pi / response

    init(session: ReadingSession, pictures: Pictures, previews: Previews, tone: Tone) {
        self.session = session
        self.pictures = pictures
        self.previews = previews
        self.tone = tone
        style = UserDefaults.standard.string(forKey: "turnStyle").flatMap(Style.init) ?? .strip
        super.init(frame: .zero)
        backgroundColor = .ink
        clipsToBounds = true
        addSubview(strip)
        taps.handler = { [weak self] p in self?.tapped(p) }
        taps.began = { [weak self] in self?.delegate?.pagerDidTouch() }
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
        guard bounds.size != strip.bounds.size, bounds.width > 0 else { return }
        strip.bounds.size = bounds.size
        strip.center = CGPoint(x: bounds.midX, y: bounds.midY)
        reset()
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

    /// The leaves around the current one may have changed.
    func regroup() {
        guard bounds.width > 0 else { return }
        if leaves[target] != session.leaf { return reset() }
        for n in leaves.keys where n != target { leaves[n] = nil }
        if isMoving { regroupLater = true; return }
        let now = slots[target]
        for (n, v) in slots where n != target { recycle(v); slots[n] = nil }
        // On screen: only a change that shows is worth a redraw.
        if let now, let leaf = now.leaf, !now.isSharp { now.show(leaf, session, zoom: zoom) }
        fill()
        place()
        refreshPictures(animated: false)
    }
    private var regroupLater = false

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

    private func pitch(_ a: FaceView, _ b: FaceView) -> CGFloat {
        let w = bounds.width, px = 1 / max(traitCollection.displayScale, 1)
        switch style {
        // As close as it gets while neither shows beside the other at rest.
        case .strip: return ((w + max(a.shownWidth, b.shownWidth)) / 2).rounded(.up) + px
        case .tight: return ((a.shownWidth + b.shownWidth) / 2 / px).rounded(.up) * px + px
        case .sheet: return w
        }
    }

    /// Have the leaves around the target ready, and put each beside the last.
    private func fill() {
        for n in [target, target + 1, target - 1, target + 2] where slots[n] == nil {
            guard let l = leaf(n) else { continue }
            let v = spare.popLast() ?? FaceView(frame: bounds)
            v.frame.size = bounds.size
            v.scroll.frame = v.bounds
            v.alpha = 1
            v.layer.zPosition = CGFloat(n)
            v.backgroundColor = style == .sheet ? .ink : .clear
            v.show(l, session, zoom: zoom, fromEnd: n < target)
            v.onZoom = { [weak self, weak v] z in if let v { self?.zoomed(v, z) } }
            v.onPinch = { [weak self] in self?.delegate?.pagerDidTouch() }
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
        for (n, v) in slots { v.center = CGPoint(x: bounds.midX + slotX(n), y: bounds.midY) }
    }

    private func slotX(_ n: Int, at p: Double? = nil) -> CGFloat {
        guard style == .sheet else { return x[n] ?? 0 }
        let d = Double(n) - (p ?? Double(target))
        return d > 0 ? -bounds.width * min(1, d) : bounds.width * 0.22 * min(1, -d)
    }

    /// Model position: the target in the middle.
    private var home: CGFloat { bounds.midX - (style == .sheet ? 0 : x[target] ?? 0) }
    private var stripX: CGFloat {
        get { strip.layer.position.x }
        set { strip.layer.position.x = newValue }
    }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stripX = home
        if style == .tight { for (n, v) in slots { v.alpha = n == target ? 1 : 0 } }
        CATransaction.commit()
    }

    /// Slots no longer near what is or will be on screen.
    private func trim() {
        for (n, v) in slots where n < target - 1 || n > target + 2 {
            recycle(v)
            slots[n] = nil
            x[n] = nil
        }
        for n in leaves.keys where n < target - 2 || n > target + 4 { leaves[n] = nil }
        for n in x.keys where slots[n] == nil { x[n] = nil }
    }

    // MARK: Turning

    /// Turn one leaf, or go on within an enlarged one.
    func advance(_ forward: Bool) {
        if current?.step(forward ? 1 : -1) == true { return }
        turn(forward)
    }

    private func turn(_ forward: Bool, from released: (x: CGFloat, velocity: CGFloat)? = nil) {
        let step = forward ? 1 : -1
        guard let next = leaf(target + step) else {
            if let released { fly(from: released.x, velocity: released.velocity) } else { nudge(forward) }
            delegate?.pagerHitEnd(forward: forward)
            return
        }
        PerfMonitor.shared?.turnBegan()
        let before = home
        target += step
        session.turned(to: next, forward: forward)
        fill()
        if style == .tight { for (n, v) in slots where abs(n - target) <= 1 { v.alpha = 1 } }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stripX = home
        CATransaction.commit()
        if let released {
            fly(from: released.x, velocity: released.velocity)
        } else if style == .sheet {
            for (n, v) in slots {
                let d = slotX(n, at: Double(target - step)) - slotX(n)
                if d != 0 { spring(v.layer, from: d, velocity: 0) }
            }
        } else {
            spring(strip.layer, from: before - home, velocity: 0)
        }
        refreshPictures(animated: false)
        delegate?.pagerTurned(to: next, forward: forward)
        if let v = current { PerfMonitor.shared?.turning(to: v) }
    }

    /// Show the turn that was made on the other screen.
    func follow(forward: Bool) {
        guard bounds.width > 0 else { return }
        let before = home
        target += forward ? 1 : -1
        if leaves[target] != session.leaf { return reset() }
        fill()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stripX = home
        CATransaction.commit()
        spring(strip.layer, from: before - home, velocity: 0)
        refreshPictures(animated: false)
    }

    /// Add one spring that starts `from` points off and ends at rest.
    private func spring(_ layer: CALayer, from: CGFloat, velocity: CGFloat) {
        let a = CASpringAnimation(keyPath: "position.x")
        a.isAdditive = true
        a.mass = 1
        a.stiffness = Self.omega * Self.omega
        a.damping = 2 * Self.omega
        a.fromValue = from
        a.toValue = 0
        // Core Animation counts velocity in units of the distance to go. More
        // than this would swing past the page.
        if from != 0 { a.initialVelocity = min(max(-velocity / from, 0), Self.omega) }
        a.duration = Self.reduceMotion ? 0.001 : 0.62
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        inFlight += 1
        let id = flight
        a.delegate = AnimationEnd { [weak self] in self?.landed(id) }
        layer.add(a, forKey: nil)
    }

    private static var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    private func fly(from: CGFloat, velocity: CGFloat) {
        if style == .sheet {
            // `from` is the progress of the finger here.
            for (n, v) in slots {
                let d = slotX(n, at: Double(from)) - slotX(n)
                if abs(d) > 0.1 { spring(v.layer, from: d, velocity: velocity) }
            }
            place()
            fill()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stripX = home
        CATransaction.commit()
        spring(strip.layer, from: from - home, velocity: velocity)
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
            regroup()
        }
        trim()
        // Keep the numbers small; the strip would otherwise walk off forever.
        let shift = x[target] ?? 0
        if style != .sheet, abs(shift) > 20_000 {
            for n in x.keys { x[n]! -= shift }
        }
        // Neighbours wait at the end that is reached first.
        if zoom > 1 { for (n, v) in slots where n != target { v.setZoom(zoom, fromEnd: n < target) } }
        fill()
        place()
        refreshPictures(animated: true)
        PerfMonitor.shared?.settled()
    }

    private func stopFlights() {
        flight += 1
        inFlight = 0
        strip.layer.removeAllAnimations()
        for v in slots.values { v.layer.removeAllAnimations() }
    }

    // MARK: Pictures

    /// The face being read may be enlarged; its neighbours will be too, by
    /// the time they are reached.
    private func sharpness(_ n: Int) -> CGFloat { abs(n - target) <= 1 ? zoom : 1 }

    func refreshPictures(animated: Bool) {
        var keys: [Pictures.Key] = []
        for n in [target, target + 1, target - 1, target + 2] {
            guard let v = slots[n] else { continue }
            keys += v.keys(tone: tone, sharpness: sharpness(n))
        }
        pictures.want(keys)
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
        guard delegate?.pagerShouldIgnoreTap() != true, pull == .none, current?.scroll.isZooming != true else { return }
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
        let across = abs(v.x) > abs(v.y)
        guard let c = current, c.isEnlarged else { return true }
        // Enlarged, a finger moves the page; at its edge it turns it.
        return across && abs(v.x) > abs(v.y) * 1.4 && c.isAtEdge(movingRight: v.x > 0)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g === taps || other === taps
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        g === pan && other is UIPanGestureRecognizer && other.view is UIScrollView
    }

    private var progress: CGFloat = 0

    @objc private func panned() {
        switch pan.state {
        case .began:
            let v = pan.velocity(in: self)
            pull = abs(v.x) > abs(v.y) ? .across : .along
            if pull == .across {
                // Take hold of the strip where it is.
                let seen = (strip.layer.presentation() ?? strip.layer).position.x - strip.layer.position.x
                grabbed = stripX + seen
                stopFlights()
                if style == .tight { for s in slots.values { s.alpha = 1 } }
                drag(0)
            }
            fallthrough
        case .changed:
            if pull == .across { drag(pan.translation(in: self).x) } else { along() }
        case .ended, .cancelled, .failed:
            if pull == .across { release(pan.velocity(in: self).x) } else { along() }
            pull = .none
        default: break
        }
    }

    private func along() {
        delegate?.pagerPulled(pan.translation(in: self).y, pan.velocity(in: self).y, pan.state)
    }

    private func drag(_ dx: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if style == .sheet {
            var p = dx / bounds.width
            if (p > 0 && slots[target + 1] == nil) || (p < 0 && slots[target - 1] == nil) { p *= 0.25 }
            progress = CGFloat(target) + min(max(p, -1), 1)
            for (n, v) in slots { v.center.x = bounds.midX + slotX(n, at: Double(progress)) }
            return
        }
        var to = grabbed + dx
        let off = to - home
        // Nothing there: the strip gives a little and pulls back.
        if (off > 0 && slots[target + 1] == nil) || (off < 0 && slots[target - 1] == nil) {
            to = home + off * 0.25
        }
        stripX = to
    }

    private func release(_ velocity: CGFloat) {
        let at = style == .sheet ? (progress - CGFloat(target)) * bounds.width : stripX - home
        // Where the finger would have carried it.
        let thrown = at + velocity * 0.12
        let half = bounds.width * 0.3
        let from = style == .sheet ? progress : stripX
        if pan.state == .ended, abs(thrown) > half, (thrown > 0) == (at > 0) || abs(at) < 4 {
            turn(thrown > 0, from: (from, velocity))
        } else {
            fly(from: from, velocity: velocity)
            if inFlight == 0 { settle() }
        }
    }
}

/// Reports every finger that touches and lifts without moving, on its own.
///
/// Two thumbs drumming overlap: the second is down before the first is up. A
/// tap recognizer takes that for a two-finger touch and drops both.
final class TapStream: UIGestureRecognizer {
    var handler: ((CGPoint) -> Void)?
    var began: (() -> Void)?
    private var down: [UITouch: (at: CGPoint, time: TimeInterval)] = [:]

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        began?()
        for t in touches { down[t] = (t.location(in: view), t.timestamp) }
        // Fingers that land together are a pinch about to start.
        if down.count > 1 {
            for (a, x) in down { for (b, y) in down where a !== b && abs(x.time - y.time) < 0.035 { down[a] = nil; down[b] = nil } }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for t in touches {
            guard let d = down[t] else { continue }
            let p = t.location(in: view)
            if hypot(p.x - d.at.x, p.y - d.at.y) > 12 { down[t] = nil }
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

    override func reset() { down = [:] }
}

private final class AnimationEnd: NSObject, CAAnimationDelegate {
    let done: () -> Void
    init(_ done: @escaping () -> Void) { self.done = done }
    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) { done() }
}
