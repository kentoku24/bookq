import BookqCore
import UIKit

/// What the turning pages need from the reader's engine.
@MainActor
protocol PageCurlHost: AnyObject {
    /// A spread's pages and where they rest, in the overlay's coordinates;
    /// nil for one that is no paper.
    func curlSpread(_ spread: Int) -> LeafLayout.Spread?
    /// What the strip would show for a page out of memory.
    func curlPicture(ofPage page: Int) -> CurlPicture?
    /// The page on that side of `spread` is turned as a sheet. If not, the
    /// finger lifts nothing there.
    func curlLifts(from spread: Int, forward: Bool) -> Bool
    /// A finger takes hold of the book: said once for every drag, before
    /// anything that comes of it.
    func curlWillFollowFinger()
    /// The finger has moved a page: its touch is no tap.
    func curlFollowedFinger()
    /// The finger is off. `pastEnd`: it turned on from the last page.
    func curlReleased(pastEnd: Bool)
    /// By the reader's hand the book now shows mostly `spread`.
    func curlTurned(to spread: Int)
    /// The last sheet is down and the overlay gone.
    func curlRested(on spread: Int)
}

/// Turns the reader's pages as paper: the finger carries a sheet, a tap or a
/// key sends one over, and several can be in the air at once.
///
/// It owns the motion and the picture of it, not the book. While anything
/// moves its overlay covers the strip, which the engine has already moved to
/// where the pages lead; when the last sheet is down the overlay goes away
/// and the strip underneath shows the same picture. Which spread is current
/// stays the session's business (`PageCurlHost`).
@MainActor
final class PageCurl: NSObject {
    /// What stays the same while pages turn.
    struct Setting: Equatable {
        var size: CGSize = .zero
        var direction: ReadingDirection = .rightToLeft
        /// Between the two pages of a spread.
        var gap: CGFloat = 0
        var background = CurlColour.black
        /// Of a page without a bitmap.
        var frame = CurlColour.black
        /// Of a sheet's blank back.
        var paper = CurlColour.paper
    }

    // MARK: Tuning

    /// Where a page turned by a key seems to be held: past the middle, so
    /// the lower corner leads.
    static let defaultHold = 0.72
    /// Drags steeper than this (|dy| : |dx|) do not lift a page.
    static let steepestDrag: CGFloat = 2
    /// Travel after which a touch is a drag and not a tap.
    static let tapSlop: Double = 8
    /// Rest after which the pages around the reader are made ready.
    static let restDelay = Duration.milliseconds(120)
    /// Pull (rad/s) that brings the book back at its first and last page.
    static let pullOmega: Double = 18
    /// How much of a finger's speed the book keeps when it lets go there.
    static let pullRubber: Double = 0.35

    // MARK: State

    let view: CurlOverlayView
    /// Installed by the engine, which also decides when it may begin.
    let pan = UIPanGestureRecognizer()
    var setting = Setting() {
        didSet {
            guard setting != oldValue else { return }
            layouts.removeAll()
            needsFrame = true
        }
    }
    /// Slows time down (UI tests).
    var timeScale: Double = 1

    private weak var host: (any PageCurlHost)?
    private let textures: CurlTextureStore
    private var book = CurlBook(count: 0, at: 0)
    private var layouts: [ClosedRange<Int>: LeafLayout] = [:]
    /// Pages worth a texture: those around the reader and those in the air.
    private var wanted: Set<Int> = []
    private var preparation: Task<Void, Never>?
    /// Spread last told to (or by) the engine.
    private var faced = 0
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private var needsFrame = false

    /// The finger's drag. Everything is measured from where it began: one
    /// side of that point turns on, the other back.
    private struct Drag {
        struct Held {
            var span: ClosedRange<Int>
            var forward: Bool
            /// Lifted off the page by this drag, not caught in the air.
            var isFresh: Bool
            var grab: CurlGrab
            /// How the sheet was held before, when it was caught.
            var hold: Double
            var lean: Double
        }
        /// Nothing to turn that way: the whole book gives a little.
        struct Pull {
            var forward: Bool
            /// Where the finger was when the book began to give, and how far
            /// it was out of place then (still coming back from the last pull).
            var origin: Double
            var base: Double
        }
        var origin: Double
        var originY: Double
        var held: Held?
        var pull: Pull?
        /// Where a pull would begin: where the finger came down, or how far it
        /// has got while the last page was still on its way.
        var pullsFrom: Double
        /// Spread that was open when the finger came down.
        var from: Int
        /// The engine knows of it.
        var isTold = false
        /// It has gone too far for a tap. Until then the page that a finger
        /// catches in the air still counts as turned: a tap means the next.
        var isPastTap = false
    }
    private var drag: Drag?
    /// How far the book is out of place, pulled past its first or last page,
    /// and how fast it moves (along the turn).
    private var pull = PagerSpring.State(displacement: 0, velocity: 0)

    /// Pages are moving, or the finger holds one.
    private(set) var isActive = false
    /// Frames shown so far.
    private(set) var framesDrawn = 0
    var isDragging: Bool { drag?.held != nil || drag?.pull != nil }

    init(renderer: CurlRenderer, host: any PageCurlHost) {
        self.host = host
        view = CurlOverlayView(renderer: renderer)
        textures = CurlTextureStore(queue: renderer.pipelines.queue)
        super.init()
        textures.onReady = { [weak self] _ in self?.needsFrame = true }
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = .continuous
        // A drag that begins on a page's 再読み込み button is not a press of it.
        pan.cancelsTouchesInView = true
        pan.addTarget(self, action: #selector(handlePan))
        pan.isEnabled = false
    }

    // MARK: - From the engine

    /// The book as it lies open at `spread`. `shared`: see `CurlBook`.
    func open(count: Int, at spread: Int, shared: Set<Int>) {
        _ = land()
        book = CurlBook(count: count, at: spread, shared: shared)
        faced = spread
        layoutChanged()
        // The book may have been put together anew: a texture that nothing
        // vouches for may be another page's by now.
        for page in wanted where host?.curlPicture(ofPage: page) == nil { textures.drop(page) }
    }

    /// The strip rests on `spread`: be ready to turn from there. The
    /// textures wait a moment, so that jumping along the slider makes them
    /// only where it stops.
    func rest(at spread: Int) {
        guard !isActive else { return }
        if spread != book.target {
            book = CurlBook(count: book.count, at: spread, shared: book.shared)
            faced = spread
        }
        preparation?.cancel()
        preparation = Task { [weak self] in
            try? await Task.sleep(for: Self.restDelay)
            guard !Task.isCancelled, let self else { return }
            self.prepare()
        }
    }

    /// Turn to `spread`. `y` is where on screen it was asked for. False
    /// when that is where the book lies open already.
    func turn(to spread: Int, at y: CGFloat?) -> Bool {
        let hold = y.flatMap { y in
            layout(of: spread < book.target ? book.target - 1 : book.target)
                .map { (Double(y) - $0.front.minY) / $0.front.height }
        }
        drag = nil   // its touch has become a command
        book.turn(to: spread, hold: min(max(hold ?? Self.defaultHold, 0), 1))
        faced = spread
        guard !book.isResting else { return false }
        begin()
        return true
    }

    /// Everything down at once. Returns the spread that lies open then, or
    /// nil when nothing was moving. The engine is not told: it asked.
    func land() -> Int? {
        guard isActive else { return nil }
        // To where the engine has been told: the strip is there.
        endDrag { leaf in leaf.high == faced ? 1 : -1 }
        if pan.state == .began || pan.state == .changed, pan.isEnabled {
            pan.isEnabled = false
            pan.isEnabled = true
        }
        book.land()
        faced = book.target
        end()
        return book.target
    }

    /// Page sizes or places have changed.
    func layoutChanged() {
        layouts.removeAll()
        needsFrame = true
        // The same bitmaps may lie elsewhere in their frames.
        for page in wanted {
            guard let picture = host?.curlPicture(ofPage: page) else { continue }
            textures.frameChanged(page: page, picture: picture)
            textures.prepare(page: page, picture: picture)
        }
    }

    /// Have the pages around the reader ready to turn.
    private func prepare() {
        preparation?.cancel()
        var pages: Set<Int> = []
        for spread in (book.target - 1)...(book.target + 1) where (0..<book.count).contains(spread) {
            pages.formUnion(host?.curlSpread(spread)?.pages ?? [])
        }
        for leaf in book.leaves {
            guard let layout = layout(leaf.low...leaf.high) else { continue }
            pages.formUnion([layout.front, layout.back, layout.revealed, layout.covered]
                .compactMap { $0?.page })
        }
        wanted = pages
        textures.keep(only: pages)
        for page in pages { pageChanged(page) }
    }

    /// The strip may show another bitmap for this page than before.
    func pageChanged(_ page: Int) {
        guard wanted.contains(page), let picture = host?.curlPicture(ofPage: page) else { return }
        textures.prepare(page: page, picture: picture)
    }

    /// The strip shows an empty frame for this page now.
    func pageEmptied(_ page: Int) {
        textures.drop(page)
        needsFrame = true
    }

    /// Memory is short: a turn makes its textures again when it starts.
    func releaseTextures() {
        guard !isActive else { return }
        preparation?.cancel()
        wanted = []
        textures.keep(only: [])
    }

    /// Some of `spread` is to be seen in the frame last drawn, with its
    /// bitmap (the perf monitor's "on screen").
    func shows(_ spread: Int) -> Bool {
        guard isActive, !book.leaves.isEmpty else { return isActive && spread == book.target }
        return book.leaves.contains { leaf in
            guard let layout = layout(leaf.low...leaf.high) else { return false }
            // A point of the page that comes up, or of the one going.
            let point = 1 / max(layout.front.maxU, 1)
            let isSeen = leaf.high == spread && 1 - leaf.edge > point
                || leaf.low == spread && 1 + leaf.edge > point
            let pages = host?.curlSpread(spread)?.pages ?? []
            return isSeen && pages.allSatisfy { textures.texture(ofPage: $0) != nil }
        }
    }

    // MARK: - The finger

    @objc private func handlePan() {
        // The recognizer has already used up some travel when it begins;
        // the page moves from there. A trackpad scrolls without moving its
        // pointer, so the position is built from the translation.
        let translation = pan.translation(in: view)
        switch pan.state {
        case .began:
            let location = pan.location(in: view)
            panOffset = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            dragBegan(at: location)
        case .changed:
            dragMoved(to: CGPoint(x: panOffset.x + translation.x, y: panOffset.y + translation.y))
        case .ended:
            dragEnded(at: CGPoint(x: panOffset.x + translation.x, y: panOffset.y + translation.y),
                      velocity: pan.velocity(in: view))
        default:
            dragCancelled()
        }
    }

    private var panOffset = CGPoint.zero

    func dragBegan(at point: CGPoint) {
        let x = along(point.x)
        drag = Drag(origin: x, originY: Double(point.y), pullsFrom: x, from: book.target)
    }

    func dragMoved(to point: CGPoint) {
        guard var drag else { return }
        let x = along(point.x), y = Double(point.y)

        if let held = drag.held, held.isFresh, held.grab.isBack(finger: x, forward: held.forward) {
            // Back past where the page was lifted: it lies down again, and
            // from here on the finger means the one on the other side.
            book.release(commit: nil, speed: 0)
            drag.held = nil
        }
        if drag.held == nil {
            let dx = x - drag.origin, dy = y - drag.originY
            if let start = drag.pull, start.forward ? x > start.origin : x < start.origin {
                give(to: x, from: start)
            } else if abs(dx) >= 1, abs(dy) <= abs(dx) * Self.steepestDrag {
                drag.pull = nil
                take(forward: dx > 0, x: x, y: y, for: &drag)
            }
        }
        if let held = drag.held { carry(held, x: x, y: y, from: drag) }
        if abs(x - drag.origin) > Self.tapSlop {
            drag.isPastTap = true
            host?.curlFollowedFinger()
        }
        self.drag = drag
        needsFrame = true
        if isDragging, !isActive { begin() }
        tellFacing()
    }

    func dragEnded(at point: CGPoint, velocity: CGPoint) {
        dragMoved(to: point)
        guard var drag else { return }
        let x = along(point.x)
        let speed = setting.direction == .rightToLeft ? Double(velocity.x) : -Double(velocity.x)
        let commit = Self.commit(travel: x - drag.origin, speed: speed,
                                 width: Double(setting.size.width))
        if !isDragging, let commit, abs(velocity.y) <= abs(velocity.x) * Self.steepestDrag {
            // Flicked so quickly that the finger was gone before it had moved
            // the page.
            take(forward: commit > 0, x: x, y: Double(point.y), for: &drag)
            self.drag = drag
            if isDragging, !isActive { begin() }
        }
        // On from the last page, also while that one is still coming down.
        let pastEnd = commit == 1 && drag.held == nil && book.target == book.count - 1
            && (drag.pull != nil || abs(velocity.y) <= abs(velocity.x) * Self.steepestDrag)
        if drag.pull != nil { pull.velocity = speed * Self.pullRubber }
        endDrag(speed: drag.held?.grab.speed(finger: x, speed: speed) ?? 0) { _ in commit }
        if book.target != drag.from {
            PerfMonitor.shared?.turnBegan(toSpread: book.target, at: CACurrentMediaTime(),
                                          input: .swipe)
        }
        tellFacing()
        prepare()
        host?.curlReleased(pastEnd: pastEnd)
    }

    /// Which way a released page goes: +1 over, −1 back, nil to where it was
    /// going anyway. The rule the strip and the web use for a swipe; where
    /// that leaves it open, any flick decides, as it does for a paging
    /// scroll view.
    static func commit(travel: Double, speed: Double, width: Double) -> Int? {
        let travel = CGFloat(travel), velocity = CGFloat(speed)
        if let commit = PageTurnMath.commitDirection(
            translation: travel,
            predicted: travel + PageTurnMath.projectedDistance(velocity: velocity),
            viewWidth: CGFloat(width)) { return commit }
        guard abs(velocity) > ReaderPagerController.flickVelocity else { return nil }
        return velocity > 0 ? 1 : -1
    }

    func dragCancelled() {
        guard drag != nil else { return }
        endDrag { _ in nil }
        tellFacing()
        host?.curlReleased(pastEnd: false)
    }

    /// Lift the page on the side the finger goes to, or catch the one that
    /// is flying the other way.
    private func take(forward: Bool, x: Double, y: Double, for drag: inout Drag) {
        guard host?.curlLifts(from: book.target, forward: forward) != false else { return }
        if !drag.isTold {
            drag.isTold = true
            host?.curlWillFollowFinger()
        }
        let spread = forward ? book.target : book.target - 1
        let hold = layout(of: spread).map { (y - $0.front.minY) / $0.front.height } ?? 0.5
        guard let leaf = book.grab(forward: forward, hold: min(max(hold, 0), 1)),
              let layout = layout(leaf.low...leaf.high) else {
            book.release(commit: nil, speed: 0)   // no size known for it
            guard book.isResting else {
                drag.pullsFrom = x
                return
            }
            let start = Drag.Pull(forward: forward, origin: drag.pullsFrom, base: pull.displacement)
            drag.pull = start
            give(to: x, from: start)
            return
        }
        drag.held = .init(span: leaf.low...leaf.high, forward: forward,
                          isFresh: leaf.turned == (forward ? 0 : 1),
                          grab: CurlGrab(finger: drag.origin, turned: leaf.turned,
                                         path: layout.path),
                          hold: leaf.hold - min(max(hold, 0), 1), lean: leaf.lean)
        loadTexturesNow()
    }

    private func carry(_ held: Drag.Held, x: Double, y: Double, from drag: Drag) {
        guard let leaf = book.leaves.first(where: \.isHeld), let layout = layout(held.span)
        else { return }
        let pose = layout.pose(of: leaf)
        let width = pose.sheet.width
        let turned = held.grab.turned(finger: x)
        // A sheet caught in the air was held somewhere else: it comes round
        // to the finger as the finger moves on.
        let gone = min(abs(x - drag.origin) / (0.35 * width), 1)
        let before = 1 - gone * gone * (3 - 2 * gone)
        // Up or down, the finger drags the edge along and the fold leans.
        // Hardly lifted paper cannot lean, so a drag that starts steeply
        // does not whip it round.
        let pulled = (1 - cos(.pi * turned)) * width
        let lean = (drag.originY - y) / (pulled + 0.25 * width)
        book.drag(turned: turned, hold: (y - pose.top) / pose.sheet.height + held.hold * before,
                  lean: lean + held.lean * before)
    }

    private func endDrag(speed: Double = 0, commit: (CurlLeaf) -> Int?) {
        guard drag != nil else { return }
        drag = nil
        if let leaf = book.leaves.first(where: \.isHeld) {
            book.release(commit: commit(leaf), speed: speed)
        }
    }

    private func tellFacing() {
        guard drag?.isPastTap != false, book.facing != faced else { return }
        faced = book.facing
        host?.curlTurned(to: faced)
    }

    private func give(to x: Double, from start: Drag.Pull) {
        pull = .init(displacement: start.base + Self.give(x - start.origin,
                                                          width: Double(setting.size.width)),
                     velocity: 0)
    }

    /// How far the book gives when it is pulled past its end: like a scroll
    /// view's bounce, less and less up to a quarter of the screen.
    static func give(_ travel: Double, width: Double) -> Double {
        guard width > 0 else { return 0 }
        let limit = width / 4
        let give = limit * (1 - 1 / (abs(travel) * 0.5 / limit + 1))
        return travel < 0 ? -give : give
    }

    /// A screen x along the turn: growing the way the pages go.
    private func along(_ x: CGFloat) -> Double {
        Double(setting.direction == .rightToLeft ? x : setting.size.width - x)
    }

    // MARK: - Time

    private func begin() {
        loadTexturesNow()
        prepare()
        if !isActive {
            isActive = true
            lastTimestamp = nil
            let link = CADisplayLink(target: LinkProxy(self), selector: #selector(LinkProxy.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        draw()
    }

    private func end() {
        link?.invalidate()
        link = nil
        isActive = false
        pull = .init(displacement: 0, velocity: 0)
        view.hide()
    }

    fileprivate func tick(_ link: CADisplayLink) {
        // Where things are when this frame is on screen.
        let now = link.targetTimestamp
        let elapsed = (now - (lastTimestamp ?? now - link.duration)) * timeScale
        lastTimestamp = now
        if book.leaves.contains(where: { !$0.isHeld }) || !book.isResting && drag?.held == nil {
            _ = book.step(elapsed)
            needsFrame = true
        }
        if drag?.pull == nil, pull != .init(displacement: 0, velocity: 0) {
            pull = PagerSpring.step(pull, dt: elapsed, omega: Self.pullOmega)
            if pull.isAtRest { pull = .init(displacement: 0, velocity: 0) }
            needsFrame = true
        }
        if !isDragging, book.isResting, pull == .init(displacement: 0, velocity: 0) {
            end()
            host?.curlRested(on: book.target)
        } else if needsFrame {
            draw()
        }
        PerfMonitor.shared?.checkReader(during: link)
    }

    // MARK: - The picture

    private func layout(_ span: ClosedRange<Int>) -> LeafLayout? {
        if let known = layouts[span] { return known }
        guard let host, let low = host.curlSpread(span.lowerBound),
              let high = host.curlSpread(span.upperBound),
              let layout = LeafLayout(from: low, to: high, direction: setting.direction,
                                      screenWidth: setting.size.width, gap: setting.gap)
        else { return nil }
        if layouts.count > 24 { layouts.removeAll() }
        layouts[span] = layout
        return layout
    }

    /// The sheet from `spread` to the next one.
    private func layout(of spread: Int) -> LeafLayout? {
        guard spread >= 0, spread + 1 < book.count else { return nil }
        return layout(spread...(spread + 1))
    }

    /// A page about to be shown that has a bitmap but no texture that fits: the
    /// frame waits for it. Usually `prepare` has long done it.
    private func loadTexturesNow() {
        for leaf in book.leaves {
            guard let layout = layout(leaf.low...leaf.high) else { continue }
            for page in [layout.front, layout.back, layout.revealed, layout.covered].compactMap({ $0?.page })
            where textures.isMissing(page) {
                if let picture = host?.curlPicture(ofPage: page) {
                    textures.prepareNow(page: page, picture: picture)
                }
            }
        }
        if book.leaves.isEmpty {
            for page in host?.curlSpread(book.target)?.pages ?? [] where textures.isMissing(page) {
                if let picture = host?.curlPicture(ofPage: page) {
                    textures.prepareNow(page: page, picture: picture)
                }
            }
        }
    }

    private func print(ofPage page: Int) -> CurlScene.Print {
        textures.texture(ofPage: page).map { .picture($0) } ?? .colour(setting.frame)
    }

    /// The frame to show now; nil when a page has no known place.
    func scene() -> CurlScene? {
        var scene = bareScene()
        scene?.paper = setting.paper
        return scene
    }

    private func bareScene() -> CurlScene? {
        var run: [(layout: LeafLayout, leaf: CurlLeaf)] = []
        for leaf in book.leaves {
            guard let layout = layout(leaf.low...leaf.high) else { return nil }
            run.append((layout, leaf))
        }
        if !run.isEmpty {
            return CurlScene(run: run, shift: pull.displacement, size: setting.size,
                             direction: setting.direction, background: setting.background,
                             print: print(ofPage:))
        }
        guard let spread = host?.curlSpread(book.target) else { return nil }
        let shift = setting.direction == .rightToLeft ? pull.displacement : -pull.displacement
        let pages = zip(spread.pages, spread.frames).map { page, frame in
            let frame = frame.offsetBy(dx: shift, dy: 0)
            return CurlScene.Page(frame: frame, shown: frame, print: print(ofPage: page))
        }
        return CurlScene(resting: pages, size: setting.size, direction: setting.direction,
                         background: setting.background)
    }

    private func draw() {
        guard let scene = scene() else { return }
        guard view.show(scene) else { return }
        needsFrame = false
        framesDrawn += 1
    }
}

/// Breaks the CADisplayLink → target retain cycle.
@MainActor
private final class LinkProxy: NSObject {
    private weak var curl: PageCurl?

    init(_ curl: PageCurl) {
        self.curl = curl
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let curl else { return link.invalidate() }
        curl.tick(link)
    }
}

extension CurlColour {
    /// `color` as the display's encoded values; black if it has none.
    init(_ color: UIColor) {
        let converted = color.cgColor.converted(to: CurlTexture.colorSpace,
                                                intent: .defaultIntent, options: nil)
        guard let parts = converted?.components, parts.count >= 3 else {
            self = .black
            return
        }
        self.init(red: Float(parts[0]), green: Float(parts[1]), blue: Float(parts[2]))
    }
}
