import BookqCore
import SwiftUI
import UIKit

/// The reading engine: native paging, zoom, taps, keys and VoiceOver.
///
/// ```
/// view (ReaderRootView)
///  └ zoomScrollView        zoom 1…4×; pans only while zoomed
///     └ stripContainer     viewForZooming, viewport-sized
///        └ pagerScrollView isPagingEnabled strip of spread slots
///           └ SpreadView × (current ±2, pooled)
///              └ PageImageView × 1…2
/// ```
///
/// Swipes are a real paging `UIScrollView`, so drag, momentum and the
/// rubber band are UIKit's own physics at the display's refresh rate.
/// Programmatic turns (taps, keys, VoiceOver) run additive critically
/// damped render-server springs instead of `setContentOffset(animated:)`:
/// a new tap re-targets the running spring without restarting it from rest,
/// so every tap of a burst lands one spread further and the strip never
/// stalls between them. All reading state lives in `ReaderSession`; this
/// controller only reports what the finger did and draws what it is told.
@MainActor
final class ReaderPagerController: UIViewController, ReaderEngine {
    // MARK: Tuning

    /// Gap between neighbouring spreads while they slide (each slot is wider
    /// than the screen by this much), and between the centred page and its
    /// neighbours in the landscape single-page peek strip (#496): one device
    /// pixel, the same seam as between the pages of a spread.
    nonisolated static func gutter(scale: CGFloat) -> CGFloat {
        ReaderSession.pageGap(scale: scale)
    }
    nonisolated static let maxZoom: CGFloat = 4
    /// Pinch-in that ends at or below this absolute scale (from 1×) opens
    /// the page overview.
    nonisolated static let overviewPinchScale: CGFloat = 0.6
    /// Over-pull past a zoomed page's edge that turns the page on release.
    nonisolated static let edgeTurnDistance: CGFloat = 60
    /// Content moved further than this during one touch makes it a drag:
    /// its touch-up is not also a tap-zone turn.
    nonisolated static let tapSlop: CGFloat = 8
    /// Horizontal pan speed (pt/s) above which a touch-up is a flick.
    nonisolated static let flickVelocity: CGFloat = 200

    // MARK: State

    private let session: ReaderSession
    var onClose: () -> Void

    private let rootView = ReaderRootView()
    // The two scroll views are internal (not private) only so the layout
    // tests can check their insets and offsets; nothing else touches them.
    let zoomScrollView = UIScrollView()
    private let stripContainer = UIView()
    let pagerScrollView = PagerScrollView()

    private var strip = PagerStrip(count: 0, pitch: 0, direction: .rightToLeft)
    private var pageInset: CGFloat = 0
    /// Peek strip: slot width of each spread (its page's fitted width plus
    /// the gutter), measured when first needed. Kept while the strip moves,
    /// so a page that loads under the finger does not shift the others.
    private var peekWidths: [Int: CGFloat] = [:]
    #if DEBUG
    /// Programmatic turns that slid to rest (read via `-uitestTurnProbe`).
    private var slidTurns = 0
    #endif
    private var peekActive = false
    private var layoutSize: CGSize = .zero
    private var needsRebuild = true
    private var rebuildTarget: Int?
    /// Set while the engine itself moves the pager, so the scroll delegate
    /// does not mistake it for the user's finger.
    private var isApplyingLayout = false
    /// Content offset when the current drag began (pager or zoom view).
    private var dragStartOffset: CGPoint = .zero
    /// The current touch moved content past `tapSlop`, so it is a drag.
    private var touchPannedContent = false

    /// A fast flick can page before its content has travelled `tapSlop`
    /// (the pan's start hysteresis eats the first points). A finger that
    /// merely catches a decelerating strip has ~0 velocity, so such a tap
    /// still counts.
    private var isFlicking: Bool {
        [pagerScrollView.panGestureRecognizer, zoomScrollView.panGestureRecognizer]
            .contains { pan in
                [.began, .changed, .ended].contains(pan.state)
                    && abs(pan.velocity(in: pan.view).x) > Self.flickVelocity
            }
    }
    /// Spread last reported to (or commanded by) the session.
    private var reportedSpread = 0
    private var spreadViews: [Int: SpreadView] = [:]
    private var spreadPool: [SpreadView] = []
    private var frameColor = UIColor(white: 0.12, alpha: 1)
    private var isCovered = false

    private struct Chase {
        var target: Int
    }
    private var chase: Chase?
    /// Additive render-server springs carrying programmatic turns (taps,
    /// keys, VoiceOver): each turn adds one from the model target back to
    /// the old offset; they sum to one critically damped spring.
    private static let springOmega: Double = 28
    /// At 10.5 / omega less than a pixel is left to go.
    private static let springFlightFactor: Double = 10.5
    private var springSerial = 0
    private var springKeys: Set<String> = []
    private var springDelegates: [String: AnimationEnd] = [:]
    private var springGeneration = 0
    /// While the first spring of a turn has not committed yet, the
    /// presentation layer still has no animation state; report where the
    /// strip was before the turn instead of the jumped model offset.
    private var springFallbackOffset: CGFloat = 0
    private var springPresentationSeen = false
    /// Peek-only accessory sync: the strip itself is render-server driven,
    /// while this link only retargets the two edge mask frames to the
    /// spring's visible position. Normal/spread paging never starts it.
    private var curtainSyncLink: CADisplayLink?

    private var zoomed = false
    private var resolutionFactor: CGFloat = 1
    private var pinchStartZoom: CGFloat = 1
    private var overviewOpenedByPinch = false

    private let tapStream = TapStreamRecognizer()
    private var tapTracker = TapTracker()
    /// Touches that landed while the chrome was showing and hid it; their
    /// centre tap must not toggle it straight back on at touch-up.
    private var chromeHiddenByTouch: Set<ObjectIdentifier> = []
    /// Swipe release told the session its destination before the strip
    /// gets there; once it lands the normal settle clears it.
    private var swipeTargetSpread: Int?
    /// A pan callback with no touch movement (synthesized touch streams can
    /// start one while the strip moves under a tap): ignore it so it cannot
    /// cancel a turn.
    private var isSpuriousDrag = false
    /// Touches currently tracked by the tap stream, and whether any of them
    /// moved: a drag callback without movement is a synthesized artefact.
    private var touchCount = 0
    private var touchHasMoved = false
    /// System Reduce Motion setting, replaceable in tests (a test cannot
    /// change the system setting).
    var isReduceMotionEnabled: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    /// Peek strip (#496): bands of the reader background over the screen
    /// beyond the two neighbours, where the pages two away (kept built for
    /// the next swipe) would otherwise show a sliver at each edge. Pages
    /// sliding in come out from under a band's edge instead of appearing.
    let leftCurtain = UIView()
    let rightCurtain = UIView()
    /// Kept for the bands: `apply(background:)` can run before the view
    /// loads (the host's make), and loading must not paint over it.
    private var background: ReaderBackground = .black
    private let overviewPinchRecognizer = UIPinchGestureRecognizer()
    private let edgeFeedback = UIImpactFeedbackGenerator(style: .medium)

    init(session: ReaderSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
        session.engine = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ReaderPagerController is created in code only")
    }

    // MARK: - View lifecycle

    override func loadView() {
        view = rootView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        rootView.backgroundColor = .clear

        zoomScrollView.delegate = self
        zoomScrollView.minimumZoomScale = 1
        zoomScrollView.maximumZoomScale = Self.maxZoom
        zoomScrollView.bouncesZoom = true
        zoomScrollView.isScrollEnabled = false
        zoomScrollView.contentInsetAdjustmentBehavior = .never
        zoomScrollView.showsHorizontalScrollIndicator = false
        zoomScrollView.showsVerticalScrollIndicator = false
        zoomScrollView.scrollsToTop = false
        zoomScrollView.backgroundColor = .clear
        zoomScrollView.isAccessibilityElement = false
        rootView.addSubview(zoomScrollView)
        for curtain in [leftCurtain, rightCurtain] {
            curtain.backgroundColor = background.uiColor
            curtain.isUserInteractionEnabled = false
            curtain.isAccessibilityElement = false
            curtain.isHidden = true
            rootView.addSubview(curtain)
        }

        stripContainer.backgroundColor = .clear
        stripContainer.clipsToBounds = false
        zoomScrollView.addSubview(stripContainer)

        pagerScrollView.delegate = self
        pagerScrollView.isPagingEnabled = true
        pagerScrollView.contentInsetAdjustmentBehavior = .never
        pagerScrollView.showsHorizontalScrollIndicator = false
        pagerScrollView.showsVerticalScrollIndicator = false
        pagerScrollView.decelerationRate = .fast
        pagerScrollView.alwaysBounceHorizontal = true
        pagerScrollView.alwaysBounceVertical = false
        pagerScrollView.isDirectionalLockEnabled = true
        pagerScrollView.scrollsToTop = false
        pagerScrollView.clipsToBounds = false
        pagerScrollView.backgroundColor = .clear
        // Two fingers belong to the zoom pinch, never to a page swipe.
        pagerScrollView.panGestureRecognizer.maximumNumberOfTouches = 1
        stripContainer.addSubview(pagerScrollView)

        rootView.pager = pagerScrollView
        rootView.marginViews = [zoomScrollView, stripContainer]

        configureGestures()
        configureAccessibility()
        PerfMonitor.shared?.readerProbe = self
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let target = chase?.target { finishChase(at: target) }
        PerfMonitor.shared?.turningEnded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = rootView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        // ReaderScreen reports the viewport from SwiftUI geometry; this is
        // only the fallback for a session that has not heard of one yet,
        // so the load can never stall waiting for a size.
        if session.viewport == .zero { session.viewportChanged(size) }
        guard session.loadState == .ready, session.work != nil else { return }
        if needsRebuild || size != layoutSize {
            let target = rebuildTarget ?? chase?.target ?? session.currentSpread
            rebuildTarget = nil
            layoutStrip(size: size, target: target)
        }
    }

    /// Called when the SwiftUI host goes away: stop the display link and
    /// every page load.
    func teardown() {
        stopChase()
        PerfMonitor.shared?.turningEnded()
        for view in spreadViews.values { view.prepareForReuse() }
        for view in spreadPool { view.prepareForReuse() }
    }

    // MARK: - Host inputs

    func apply(background: ReaderBackground) {
        self.background = background
        leftCurtain.backgroundColor = background.uiColor
        rightCurtain.backgroundColor = background.uiColor
        let color = Self.frameColor(for: background.uiColor)
        guard color != frameColor else { return }
        frameColor = color
        for view in spreadViews.values { view.setFrameColor(color) }
        for view in spreadPool { view.setFrameColor(color) }
    }

    /// The overview or the settings sheet covers the pager: hide it from
    /// VoiceOver and give key focus back when it is uncovered.
    func setCovered(_ covered: Bool) {
        guard covered != isCovered else { return }
        isCovered = covered
        rootView.accessibilityElementsHidden = covered
        if !covered, isViewLoaded, view.window != nil { becomeFirstResponder() }
    }

    /// Page frame shown before a bitmap lands: a shade off the background
    /// (lighter on dark, darker on white) so the page's place is visible.
    static func frameColor(for background: UIColor) -> UIColor {
        var white: CGFloat = 0
        var alpha: CGFloat = 0
        guard background.getWhite(&white, alpha: &alpha) else {
            return UIColor(white: 0.12, alpha: 1)
        }
        return UIColor(white: white > 0.5 ? white - 0.07 : white + 0.08, alpha: 1)
    }

    // MARK: - ReaderEngine

    func reloadLayout(scrollTo spread: Int) {
        needsRebuild = true
        rebuildTarget = spread
        guard isViewLoaded else { return }
        rootView.setNeedsLayout()
        rootView.layoutIfNeeded()
    }

    func scroll(to spread: Int, animated: Bool) {
        PerfMonitor.shared?.readerMoved(to: spread)
        guard isViewLoaded, !needsRebuild, strip.count > 0, strip.pitch > 0,
              (0..<strip.count).contains(spread) else {
            if needsRebuild { rebuildTarget = spread }
            if animated { session.engineDidSettle(on: spread) }
            PerfMonitor.shared?.turningEnded()
            return
        }
        if zoomed { resetZoom(animated: false) }
        // `isDragging`, not `isTracking`: a tap-zone turn runs from the touch
        // recognizer while its own finger is still down on the pager
        // (`isTracking` is true until the scroll view sees the touch end),
        // so gating on tracking made every tap turn an instant cut.
        let animate = animated && view.window != nil
            && !isReduceMotionEnabled() && !pagerScrollView.isDragging
        guard animate else {
            jump(to: spread)
            if animated { session.engineDidSettle(on: spread) }
            return
        }
        startChase(to: spread)
    }

    func resetZoom(animated: Bool) {
        guard isViewLoaded, zoomScrollView.zoomScale != 1 else { return }
        let animate = animated && !isReduceMotionEnabled()
        zoomScrollView.setZoomScale(1, animated: animate)
        if !animate { syncZoomState() }
    }

    func pageGeometryChanged() {
        guard isViewLoaded, let work = session.work, !needsRebuild else { return }
        for (s, view) in spreadViews where work.spreads[safe: s] == view.pages {
            configure(view, spread: s, in: work)
        }
        // A finger that merely rests on the screen (`isTracking`) does not
        // hold this up: nothing would come after it to catch up.
        if peekActive, chase == nil, !pagerScrollView.isDragging,
           !pagerScrollView.isDecelerating {
            remeasurePeekStrip()
        }
        // The peek pitch follows the current page's width; re-fit once the
        // strip is at rest (never under a moving finger). Only for the
        // page's own shape: the guess that stands in for a page that has
        // not loaded is the last ratio measured, and a rebuild draws both
        // neighbours again — with two widths beside it the guess flipped on
        // every pass and the layout never ended.
        if peekActive, chase == nil, !pagerScrollView.isTracking,
           !pagerScrollView.isDecelerating,
           let page = work.spreads[safe: reportedSpread]?.first,
           session.knownAspectRatio(ofPage: page) != nil,
           abs(geometry(for: layoutSize, focus: reportedSpread).strip.pitch - strip.pitch) > 0.5 {
            needsRebuild = true
            rebuildTarget = reportedSpread
            rootView.setNeedsLayout()
        }
    }

    // MARK: - Layout

    private struct Geometry {
        var strip: PagerStrip
        var pagerFrame: CGRect
        var inset: CGFloat
        var peek: Bool
    }

    /// Slot geometry for `size`. Normal: one slot per screen plus the
    /// gutter. Landscape single-page peek: the slot is the focused page's
    /// fitted width + the gutter and the pager sits centred with that
    /// width, so the neighbours show in the side margins and move with the
    /// strip (`placePeekSpreads`).
    private func geometry(for size: CGSize, focus spread: Int) -> Geometry {
        let work = session.work
        let count = work?.spreads.count ?? 0
        let direction = session.prefs.direction
        let gutter = Self.gutter(scale: view.traitCollection.displayScale)
        if session.prefs.landscapePeek, size.width >= size.height,
           work?.pageMode == .single, count > 1,
           let page = work?.spreads[safe: spread]?.first {
            let fit = ReaderWork.spreadFit(ars: [session.aspectRatio(ofPage: page)],
                                           gap: gutter, in: size)
            let pitch = min(fit.width + gutter, size.width + gutter)
            return Geometry(
                strip: PagerStrip(count: count, pitch: pitch, direction: direction),
                pagerFrame: CGRect(x: (size.width - pitch) / 2, y: 0,
                                   width: pitch, height: size.height),
                inset: max((pitch - fit.width) / 2, 0), peek: true)
        }
        let pitch = size.width + gutter
        return Geometry(
            strip: PagerStrip(count: count, pitch: pitch, direction: direction),
            pagerFrame: CGRect(x: -gutter / 2, y: 0, width: pitch, height: size.height),
            inset: gutter / 2, peek: false)
    }

    /// Full (re)build: geometry, offset at `target`, fresh spread views.
    /// Any running turn animation lands at its target first.
    private func layoutStrip(size: CGSize, target requested: Int) {
        let settlingChase = chase != nil
        stopChase()
        if settlingChase { PerfMonitor.shared?.turningEnded() }
        layoutSize = size
        needsRebuild = false
        if zoomScrollView.zoomScale != 1 { zoomScrollView.setZoomScale(1, animated: false) }
        syncZoomState()

        let count = session.work?.spreads.count ?? 0
        let target = min(max(requested, 0), max(count - 1, 0))
        let g = geometry(for: size, focus: target)

        isApplyingLayout = true
        zoomScrollView.frame = CGRect(origin: .zero, size: size)
        stripContainer.frame = CGRect(origin: .zero, size: size)
        zoomScrollView.contentSize = size
        zoomScrollView.contentOffset = .zero
        strip = g.strip
        pageInset = g.inset
        peekActive = g.peek
        peekWidths = [:]
        rootView.routesMarginTouchesToPager = g.peek
        pagerScrollView.frame = g.pagerFrame
        pagerScrollView.contentSize = CGSize(width: strip.contentWidth, height: size.height)
        pagerScrollView.contentOffset = CGPoint(x: count > 0 ? strip.offsetX(of: target) : 0, y: 0)
        isApplyingLayout = false

        for view in spreadViews.values { recycle(view) }
        spreadViews.removeAll()
        reportedSpread = target
        updateVisibleSpreads()
        updateCurtains()
        updateAccessibility()
        if settlingChase { session.engineDidSettle(on: target) }
        if let monitor = PerfMonitor.shared {
            // The new spread views place their pages later in this layout
            // pass; until then every page frame is .zero and nothing is
            // "on screen". A page already in memory was drawn by
            // `configure` above and no later callback looks again, so place
            // the pages first — or a warm open would end at the first turn,
            // or time out. Same pass either way: the frame shown is the same.
            pagerScrollView.layoutIfNeeded()
            monitor.checkReader()
        }
    }

    private func slotFrame(_ s: Int) -> CGRect {
        CGRect(x: strip.offsetX(of: s), y: 0, width: strip.pitch, height: layoutSize.height)
    }

    /// `contentOffset.x` of a continuous spread position (inverse of
    /// `PagerStrip.spreadPosition`).
    private func offsetX(atPosition position: CGFloat) -> CGFloat {
        switch strip.direction {
        case .rightToLeft: return (CGFloat(strip.count - 1) - position) * strip.pitch
        case .leftToRight: return position * strip.pitch
        }
    }

    // MARK: Peek strip

    /// The scroll view pages by one width (`strip.pitch`, the focused
    /// page's), but pages differ in width: each gets a slot of its own
    /// size, side by side, and the strip's position (2.4 = 40% of the way
    /// from spread 2 to 3) says how far they have moved. With pages of one
    /// width these are exactly the uniform slots (`slotFrame`).
    private func placePeekSpreads(at position: CGFloat) {
        let base = position.rounded(.down)
        let moved = (position - base) * peekStep(after: Int(base))
        let centre = pagerScrollView.bounds.midX
        // Higher spreads lie to the left in a right-to-left book.
        let ahead: CGFloat = strip.direction == .rightToLeft ? -1 : 1
        for (s, view) in spreadViews {
            var distance = -moved
            if s > Int(base) {
                for i in Int(base)..<s { distance += peekStep(after: i) }
            } else {
                for i in s..<Int(base) { distance -= peekStep(after: i) }
            }
            let width = peekWidth(s)
            view.frame = CGRect(x: centre + ahead * distance - width / 2, y: 0,
                                width: width, height: layoutSize.height)
        }
    }

    private func peekWidth(_ s: Int) -> CGFloat {
        if let width = peekWidths[s] { return width }
        guard s >= 0, let page = session.work?.spreads[safe: s]?.first else { return strip.pitch }
        let fit = ReaderWork.spreadFit(ars: [session.aspectRatio(ofPage: page)],
                                       gap: 2 * pageInset, in: layoutSize)
        let width = fit.width + 2 * pageInset
        peekWidths[s] = width
        return width
    }

    /// Distance between the centres of spreads `s` and `s + 1`; past either
    /// end of the book, where the strip only bounces, the uniform one.
    private func peekStep(after s: Int) -> CGFloat {
        guard s >= 0, s + 1 < strip.count else { return strip.pitch }
        return (peekWidth(s) + peekWidth(s + 1)) / 2
    }

    /// Direction sign of increasing spreads on screen in the peek layout:
    /// they lie to the left in a right-to-left book and to the right in a
    /// left-to-right one (`placePeekSpreads`).
    private var peekAheadSign: CGFloat {
        strip.direction == .rightToLeft ? -1 : 1
    }

    private func peekCenterlineOffset(at position: CGFloat) -> CGFloat {
        PeekStripCenterline.centerlineOffset(atSpreadPosition: position,
                                             count: strip.count,
                                             endPitch: strip.pitch) {
            peekStep(after: $0)
        }
    }

    private func peekSpreadPosition(atCenterlineOffset offset: CGFloat) -> CGFloat {
        PeekStripCenterline.spreadPosition(atCenterlineOffset: offset,
                                           count: strip.count,
                                           endPitch: strip.pitch) {
            peekStep(after: $0)
        }
    }

    private func peekCenterlineDistance(from: CGFloat, to: CGFloat) -> CGFloat {
        PeekStripCenterline.distance(fromSpreadPosition: from,
                                     toSpreadPosition: to,
                                     count: strip.count,
                                     endPitch: strip.pitch) {
            peekStep(after: $0)
        }
    }

    /// The pages near a resting strip may have a known shape by now. Only
    /// moves the views there are: this also runs from inside
    /// `updateVisibleSpreads`, when a page it configures is in memory.
    private func remeasurePeekStrip() {
        let position = strip.spreadPosition(atOffsetX: pagerScrollView.contentOffset.x)
        guard strip.count > 0, strip.pitch > 0, position.isFinite else { return }
        peekWidths = [:]
        placePeekSpreads(at: position)
        updateCurtains()
    }

    /// From the centre of the screen to the outer edge of the neighbour on
    /// one side, resting on `s` — at an end of the book as if there were one.
    private func peekReach(from s: Int, towardNext: Bool) -> CGFloat {
        let own = peekWidth(min(max(s, 0), strip.count - 1))
        let neighbour = towardNext ? s + 1 : s - 1
        return own / 2 + ((0..<strip.count).contains(neighbour) ? peekWidth(neighbour) : own)
    }

    /// Covers the screen beyond the current page's two neighbours while the
    /// peek strip shows at 1× — not while zoomed in (the content is scaled
    /// and the bands would hide it), nor under a pinch below 1× on its way
    /// to the overview (the shrinking strip pulls the pages two away in,
    /// and fixed bands would cut them straight down). Between two spreads
    /// each band is on its way from one resting place to the other.
    private func updateCurtains(position overridePosition: CGFloat? = nil) {
        let atOneX = abs(zoomScrollView.zoomScale - 1) <= 0.01
        let position = overridePosition
            ?? strip.spreadPosition(atOffsetX: pagerScrollView.contentOffset.x)
        guard peekActive, atOneX, strip.count > 0, position.isFinite else {
            leftCurtain.isHidden = true
            rightCurtain.isHidden = true
            return
        }
        let base = position.rounded(.down)
        func side(towardNext: Bool) -> CGFloat {
            let here = peekReach(from: Int(base), towardNext: towardNext)
            let next = peekReach(from: Int(base) + 1, towardNext: towardNext)
            return max(0, layoutSize.width / 2 - (here + (next - here) * (position - base)))
        }
        let nextIsLeft = strip.direction == .rightToLeft
        let left = side(towardNext: nextIsLeft)
        let right = side(towardNext: !nextIsLeft)
        leftCurtain.isHidden = left <= 0
        rightCurtain.isHidden = right <= 0
        leftCurtain.frame = CGRect(x: 0, y: 0, width: left, height: layoutSize.height)
        rightCurtain.frame = CGRect(x: layoutSize.width - right, y: 0, width: right,
                                    height: layoutSize.height)
    }

    /// Keep the spreads within ±2 of the visible position materialized
    /// (`PagerStrip.materializedSpreads`); the rest go back to the pool.
    private func updateVisibleSpreads() {
        guard let work = session.work, strip.count > 0, strip.pitch > 0 else {
            for view in spreadViews.values { recycle(view) }
            spreadViews.removeAll()
            return
        }
        let raw = strip.spreadPosition(atOffsetX: pagerScrollView.contentOffset.x)
        guard raw.isFinite else { return }
        let wanted: Set<Int> = strip.materializedSpreads(around: raw).map { Set($0) } ?? []
        for (s, view) in spreadViews where !wanted.contains(s) {
            recycle(view)
            spreadViews[s] = nil
        }
        for s in wanted.sorted() where spreadViews[s] == nil {
            let view = spreadPool.popLast() ?? SpreadView()
            view.frame = slotFrame(s)
            configure(view, spread: s, in: work)
            pagerScrollView.addSubview(view)
            spreadViews[s] = view
        }
        if peekActive {
            placePeekSpreads(at: raw)
            updateCurtains()
        }
    }

    private func configure(_ view: SpreadView, spread s: Int, in work: ReaderWork) {
        guard let pages = work.spreads[safe: s] else { return }
        let content = SpreadView.Content(
            spread: s, pages: pages,
            aspectRatios: pages.map { session.aspectRatio(ofPage: $0) },
            requests: pages.map { session.pageRequest($0) })
        let style = SpreadView.Style(direction: strip.direction,
                                     horizontalInset: pageInset, frameColor: frameColor)
        view.configure(content, style: style, pipeline: session.pipeline,
                       priority: priority(for: s)) { [weak self] page, ratio, laidOut in
            self?.session.pageDidLoad(page, aspectRatio: ratio, laidOutAs: laidOut)
            PerfMonitor.shared?.checkReader()
        }
        if s == focusSpread, resolutionFactor > 1 { view.setResolutionFactor(resolutionFactor) }
    }

    private func recycle(_ view: SpreadView) {
        view.prepareForReuse()
        view.removeFromSuperview()
        if spreadPool.count < 6 { spreadPool.append(view) }
    }

    /// The spread the reader is on or heading to.
    private var focusSpread: Int { chase?.target ?? reportedSpread }

    /// Where the strip visibly is, as a continuous spread position (2.4 =
    /// 40% of the way from spread 2 to 3). While an additive animation is
    /// moving the strip this reads the presentation layer; at rest the
    /// scroll view's own offset. Tests read it frame by frame.
    var visibleSpreadPosition: CGFloat {
        guard strip.pitch > 0 else { return 0 }
        if peekActive, !springKeys.isEmpty { return peekVisibleSpreadPosition }
        return strip.spreadPosition(atOffsetX: visibleContentOffsetX)
    }

    private var visibleContentOffsetX: CGFloat {
        guard !springKeys.isEmpty else {
            return pagerScrollView.contentOffset.x
        }
        if peekActive {
            // The render server moves a peek strip by physical page-centre
            // distance, while the scroll view's paging physics still use
            // uniform slots. Convert the continuous visual position back to
            // the slot-coordinate control value a finger hand-off needs.
            return offsetX(atPosition: peekVisibleSpreadPosition)
        }
        guard let presentation = pagerScrollView.layer.presentation() else {
            return springFallbackOffset
        }
        let shift = presentation.position.x - pagerScrollView.layer.position.x
        if shift == 0, !springPresentationSeen {
            return springFallbackOffset
        }
        springPresentationSeen = true
        return presentation.bounds.origin.x - shift
    }

    /// Continuous spread position of a peek strip while additive springs
    /// move it. `presentation.bounds.origin` is the jumped model offset;
    /// the presentation position shift is the sum of the active springs in
    /// screen points. Convert that physical remainder through the uneven
    /// page-centre line instead of treating it as uniform scroll content.
    private var peekVisibleSpreadPosition: CGFloat {
        let fallback = strip.spreadPosition(atOffsetX: springFallbackOffset)
        guard let presentation = pagerScrollView.layer.presentation() else {
            return fallback
        }
        let shift = presentation.position.x - pagerScrollView.layer.position.x
        if shift == 0, !springPresentationSeen {
            return fallback
        }
        springPresentationSeen = true
        let modelPosition = strip.spreadPosition(atOffsetX: presentation.bounds.origin.x)
        let centreline = peekCenterlineOffset(at: modelPosition) - peekAheadSign * shift
        return peekSpreadPosition(atCenterlineOffset: centreline)
    }

    /// The focused spread's pages load first; off-screen neighbours wait
    /// behind them so they never steal the network from the visible page.
    private func priority(for s: Int) -> ImagePriority {
        s == focusSpread ? .high : .normal
    }

    private func updatePriorities() {
        for (s, view) in spreadViews { view.setPriority(priority(for: s)) }
    }

    private func setPagerOffset(_ x: CGFloat) {
        isApplyingLayout = true
        pagerScrollView.contentOffset = CGPoint(x: x, y: 0)
        isApplyingLayout = false
        updateVisibleSpreads()
    }

    private func stopDeceleration() {
        guard pagerScrollView.isDecelerating else { return }
        isApplyingLayout = true
        pagerScrollView.setContentOffset(pagerScrollView.contentOffset, animated: false)
        isApplyingLayout = false
    }

    private func jump(to spread: Int) {
        stopChase()
        stopDeceleration()
        swipeTargetSpread = nil
        isSpuriousDrag = false
        setPagerOffset(strip.offsetX(of: spread))
        reportedSpread = spread
        didSettleLocally()
        PerfMonitor.shared?.turningEnded()
        PerfMonitor.shared?.checkReader()
    }

    /// Engine-side housekeeping once the strip rests on `reportedSpread`.
    private func didSettleLocally() {
        updatePriorities()
        updateAccessibility()
        if peekActive,
           abs(geometry(for: layoutSize, focus: reportedSpread).strip.pitch - strip.pitch) > 0.5 {
            layoutStrip(size: layoutSize, target: reportedSpread)
        } else if peekActive {
            remeasurePeekStrip()
        }
    }

    // MARK: - Programmatic turns (spring chase)

    private func startChase(to spread: Int) {
        #if DEBUG
        if chase != nil { slowTurn = false }   // `-uitestSlowFirstTurn`
        #endif
        PerfMonitor.shared?.turningBegan()
        stopDeceleration()
        let oldModelOffset = pagerScrollView.contentOffset.x
        let visible = visibleSpreadPosition
        let startSpread = CGFloat(PagerChase.startPosition(from: Double(visible), to: spread))
        var fromModelOffset = oldModelOffset
        if abs(startSpread - visible) > 1e-6 {
            stopSpringAnimations()
            let jumpOffset = offsetX(atPosition: startSpread)
            setPagerOffset(jumpOffset)
            fromModelOffset = jumpOffset
        }
        let targetOffset = strip.offsetX(of: spread)
        let delta: CGFloat
        if peekActive {
            // In the peek strip the model jump rearranges pages by their
            // real centre-to-centre distance, not by the uniform slot
            // pitch. The additive layer shift must cancel exactly that
            // physical rearrangement; using the slot pitch here made a
            // narrow→wide turn start with a visible jump. During a tap
            // burst `fromModelOffset` is the previous target rather than
            // the visible position; that is intentional, because the old
            // additive spring's remaining shift still supplies the
            // visible-position remainder and the new spring only has to
            // cover target-to-target movement.
            let fromPosition = strip.spreadPosition(atOffsetX: fromModelOffset)
            delta = peekAheadSign * peekCenterlineDistance(from: fromPosition,
                                                           to: CGFloat(spread))
        } else {
            delta = targetOffset - fromModelOffset
        }
        chase = Chase(target: spread)
        setPagerOffset(targetOffset)
        updatePriorities()
        if abs(delta) > 1e-6 {
            if springKeys.isEmpty {
                springFallbackOffset = fromModelOffset
                springPresentationSeen = false
            }
            addSpring(from: delta)
            if peekActive {
                // `setPagerOffset` already placed the masks at the model
                // target. Before the first presented frame, put them back
                // onto the strip's continuous visible position; the sync
                // link then follows the render-server spring without
                // driving the pager itself on the main thread.
                updateCurtains(position: visibleSpreadPosition)
                startCurtainSync()
            }
        } else {
            finishChase(at: spread)
        }
    }

    private var effectiveSpringOmega: Double {
        #if DEBUG
        slowTurn ? Self.springOmega * 0.3 : Self.springOmega
        #else
        Self.springOmega
        #endif
    }

    private func addSpring(from delta: CGFloat) {
        let omega = effectiveSpringOmega
        let a = CASpringAnimation(keyPath: "position.x")
        a.isAdditive = true
        a.mass = 1
        a.stiffness = CGFloat(omega * omega)
        a.damping = CGFloat(2 * omega)
        a.fromValue = delta
        a.toValue = 0
        a.duration = CFTimeInterval(Self.springFlightFactor / omega)
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120,
                                                      preferred: 120)
        springSerial += 1
        let key = "turn-\(springSerial)"
        let generation = springGeneration
        let end = AnimationEnd { [weak self] in
            self?.springDidEnd(key: key, generation: generation)
        }
        springDelegates[key] = end
        springKeys.insert(key)
        a.delegate = end
        pagerScrollView.layer.add(a, forKey: key)
    }

    /// Retarget only the two peek-edge masks to the strip's visible
    /// position. The page strip itself stays on the render server; this is
    /// the small accessory bit of frame-driven layout the masks need
    /// because they live outside the pager layer.
    fileprivate func syncCurtainsDuringSpring() {
        guard peekActive, !springKeys.isEmpty else {
            stopCurtainSync()
            return
        }
        updateCurtains(position: visibleSpreadPosition)
    }

    private func startCurtainSync() {
        guard curtainSyncLink == nil else { return }
        let link = CADisplayLink(target: PagerCurtainSyncProxy(owner: self),
                                 selector: #selector(PagerCurtainSyncProxy.tick(_:)))
        // Match the spring animation's rate request so the masks do not
        // visibly trail the strip on ProMotion; on a lower-frequency
        // display the system uses the rate the hardware can provide.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120,
                                                        preferred: 120)
        link.add(to: .main, forMode: .common)
        curtainSyncLink = link
    }

    private func stopCurtainSync() {
        curtainSyncLink?.invalidate()
        curtainSyncLink = nil
    }

    private func springDidEnd(key: String, generation: Int) {
        guard generation == springGeneration else { return }
        springKeys.remove(key)
        springDelegates[key] = nil
        guard springKeys.isEmpty, let target = chase?.target else { return }
        finishChase(at: target)
    }

    private func stopSpringAnimations() {
        springGeneration &+= 1
        for key in springKeys {
            pagerScrollView.layer.removeAnimation(forKey: key)
        }
        springKeys.removeAll()
        springDelegates.removeAll()
        springPresentationSeen = false
    }

    private func finishChase(at spread: Int) {
        stopChase()
        stopDeceleration()   // a paging snap must not move it on afterwards
        swipeTargetSpread = nil
        setPagerOffset(strip.offsetX(of: spread))
        reportedSpread = spread
        #if DEBUG
        slidTurns += 1
        #endif
        session.engineDidSettle(on: spread)
        didSettleLocally()
        PerfMonitor.shared?.turningEnded()
    }

    private func stopChase() {
        chase = nil
        stopCurtainSync()
        stopSpringAnimations()
    }

    // MARK: - Zoom

    private func syncZoomState() {
        let isZoomedNow = zoomScrollView.zoomScale > 1.01
        pagerScrollView.isScrollEnabled = !isZoomedNow
        zoomScrollView.isScrollEnabled = isZoomedNow
        guard isZoomedNow != zoomed else { return }
        zoomed = isZoomedNow
        tapTracker.zoomed = isZoomedNow
        updateCurtains()
        session.engineZoomChanged(isZoomedNow)
        if !isZoomedNow { setResolutionFactor(1) }
        updateAccessibility()
    }

    /// ≥ 1.5× re-decodes the visible pages at box × min(zoom, 3); 1× goes
    /// back to the normal box.
    private func setResolutionFactor(_ factor: CGFloat) {
        guard factor != resolutionFactor else { return }
        resolutionFactor = factor
        spreadViews[focusSpread]?.setResolutionFactor(factor)
    }

    // MARK: - Accessibility

    private func configureAccessibility() {
        rootView.isAccessibilityElement = false
        pagerScrollView.isAccessibilityElement = true
        pagerScrollView.accessibilityIdentifier = "readerPager"
        pagerScrollView.accessibilityTraits = [.adjustable]
        pagerScrollView.onAccessibilityTurn = { [weak self] intent in
            self?.accessibilityTurn(intent)
        }
        pagerScrollView.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "メニューの表示切替") { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.session.toggleChrome()
                    return self != nil
                }
            },
            UIAccessibilityCustomAction(name: "ページ一覧") { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.session.loadState == .ready else { return false }
                    self.session.overviewPresented = true
                    return true
                }
            },
            UIAccessibilityCustomAction(name: "再読み込み") { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    return self.spreadViews[self.reportedSpread]?.retryFailedPages() ?? false
                }
            },
        ]
        updateAccessibility()
    }

    private func updateAccessibility() {
        pagerScrollView.readingDirection = session.prefs.direction
        let counter = session.counterText
        pagerScrollView.accessibilityLabel = counter.isEmpty ? "ページ" : "ページ \(counter)"
        // Zoom is announced too: a swipe pans instead of turning while it
        // lasts. The UI tests read this to see that a pinch zoomed.
        var parts = [session.chapterTitle, zoomed ? "拡大中" : nil]
        #if DEBUG
        // `-uitestTurnProbe` (Debug only): how many programmatic turns
        // slid to rest, for the UI test that pins tap turns to a slide.
        if Self.turnProbe { parts.append("slid:\(slidTurns)") }
        #endif
        pagerScrollView.accessibilityValue = parts
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "、")
    }

    #if DEBUG
    private static let turnProbe =
        ProcessInfo.processInfo.arguments.contains("-uitestTurnProbe")
    /// `-uitestSlowFirstTurn` (Debug only): the first programmatic turn runs
    /// at a third of its speed, and every turn after it at full speed. A UI
    /// test's next gesture comes ~0.4 s after the last — about a whole
    /// turn — so this puts it mid-slide, with what it starts at real speed.
    private var slowTurn = ProcessInfo.processInfo.arguments.contains("-uitestSlowFirstTurn")
    #endif

    private func accessibilityTurn(_ intent: TapIntent) {
        guard session.loadState == .ready else { return }
        session.turn(intent)
        updateAccessibility()
        UIAccessibility.post(notification: .pageScrolled,
                             argument: pagerScrollView.accessibilityLabel)
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let rtl = session.prefs.direction == .rightToLeft
        func command(_ input: String, _ modifiers: UIKeyModifierFlags = [],
                     _ action: Selector, _ title: String,
                     hidden: Bool = false) -> UIKeyCommand {
            let command = UIKeyCommand(title: title, action: action, input: input,
                                       modifierFlags: modifiers)
            command.wantsPriorityOverSystemBehavior = true
            // A second binding of a listed key stays out of the iPad
            // shortcut list (it still fires).
            if hidden { command.attributes = .hidden }
            return command
        }
        return [
            command(UIKeyCommand.inputLeftArrow, [], #selector(keyLeftArrow),
                    rtl ? "次のページ" : "前のページ"),
            command(UIKeyCommand.inputRightArrow, [], #selector(keyRightArrow),
                    rtl ? "前のページ" : "次のページ"),
            command(" ", [], #selector(keyNextPage), "次のページ"),
            command(" ", .shift, #selector(keyPreviousPage), "前のページ"),
            command(UIKeyCommand.inputPageDown, [], #selector(keyNextPage), "次のページ"),
            command(UIKeyCommand.inputPageUp, [], #selector(keyPreviousPage), "前のページ"),
            command(UIKeyCommand.inputHome, [], #selector(keyChapterStart), "章の先頭"),
            command(UIKeyCommand.inputEnd, [], #selector(keyChapterEnd), "章の末尾"),
            command("g", [], #selector(keyOverview), "ページ一覧"),
            // Capital G too, as main and the web read the key ('g' or 'G').
            command("g", .shift, #selector(keyOverview), "ページ一覧", hidden: true),
            command(UIKeyCommand.inputEscape, [], #selector(keyEscape), "閉じる"),
            command("\r", [], #selector(keyToggleChrome), "メニューの表示切替"),
        ]
    }

    /// Reading keys only act on the pager itself — not under the overview
    /// or the settings sheet.
    private var readingKeysActive: Bool {
        session.loadState == .ready && !session.overviewPresented && !session.settingsPresented
    }

    @objc private func keyLeftArrow() {
        keyTurn(session.prefs.direction == .rightToLeft ? .next : .previous)
    }

    @objc private func keyRightArrow() {
        keyTurn(session.prefs.direction == .rightToLeft ? .previous : .next)
    }

    @objc private func keyNextPage() { keyTurn(.next) }

    @objc private func keyPreviousPage() { keyTurn(.previous) }

    private func keyTurn(_ intent: TapIntent) {
        guard readingKeysActive else { return }
        session.turn(intent)
    }

    @objc private func keyChapterStart() {
        guard readingKeysActive else { return }
        session.goToChapterStart()
    }

    @objc private func keyChapterEnd() {
        guard readingKeysActive else { return }
        session.goToChapterEnd()
    }

    @objc private func keyOverview() {
        guard session.loadState == .ready, !session.settingsPresented else { return }
        let open = !session.overviewPresented
        withAnimation(.easeInOut(duration: 0.2)) { session.overviewPresented = open }
    }

    @objc private func keyEscape() {
        if session.overviewPresented {
            withAnimation(.easeInOut(duration: 0.2)) { session.overviewPresented = false }
            return
        }
        guard !session.settingsPresented else { return }
        onClose()
    }

    @objc private func keyToggleChrome() {
        guard readingKeysActive else { return }
        session.toggleChrome()
    }
}

// MARK: - Gestures

extension ReaderPagerController: UIGestureRecognizerDelegate {
    private func configureGestures() {
        tapStream.cancelsTouchesInView = false
        tapStream.delaysTouchesEnded = false
        tapStream.delegate = self
        tapStream.onBegan = { [weak self] id, point, time in
            guard let self else { return }
            if self.touchCount == 0 {
                self.touchHasMoved = false
                self.touchPannedContent = false
            }
            self.touchCount += 1
            if self.chromeHiddenByTouch.isEmpty, self.session.hideChromeForPageTouch() {
                self.chromeHiddenByTouch.insert(id)
            }
            self.tapTracker.touchBegan(AnyHashable(id), at: point, time: time)
        }
        tapStream.onMoved = { [weak self] id, point in
            guard let self else { return }
            self.touchHasMoved = true
            self.tapTracker.touchMoved(AnyHashable(id), to: point)
        }
        tapStream.onEnded = { [weak self] id, time in
            guard let self else { return }
            self.touchCount = max(0, self.touchCount - 1)
            if self.touchCount == 0 { self.touchHasMoved = false }
            let hidChrome = self.chromeHiddenByTouch.remove(id) != nil
            guard let tap = self.tapTracker.touchEnded(AnyHashable(id), time: time)
            else { return }
            self.handleTap(at: tap.location, hidChrome: hidChrome)
        }
        tapStream.onCancelled = { [weak self] id in
            guard let self else { return }
            self.touchCount = max(0, self.touchCount - 1)
            if self.touchCount == 0 { self.touchHasMoved = false }
            self.chromeHiddenByTouch.remove(id)
            self.tapTracker.touchCancelled(AnyHashable(id))
        }
        rootView.addGestureRecognizer(tapStream)

        overviewPinchRecognizer.addTarget(self, action: #selector(handleOverviewPinch(_:)))
        overviewPinchRecognizer.cancelsTouchesInView = false
        overviewPinchRecognizer.delaysTouchesEnded = false
        overviewPinchRecognizer.delegate = self
        rootView.addGestureRecognizer(overviewPinchRecognizer)
    }

    /// Every zone acts on touch-up with no wait (there is no double tap to
    /// wait for). Zoomed, the edges do nothing and the centre goes back to
    /// 1× (`tapIntent`). `point` is where the finger landed, in rootView.
    private func handleTap(at point: CGPoint, hidChrome: Bool = false) {
        guard session.loadState == .ready else { return }
        // A short flick can stay inside the tap's movement tolerance while
        // the pager already pages: the swipe is the gesture, not a tap.
        guard !touchPannedContent, !isFlicking else { return }
        // Landscape single page: a tap on a neighbour showing in a margin
        // goes to that neighbour, whatever the zones say there (main's
        // "tap the page you see"). Part of each margin lies in the centre
        // zone, and with the direction and tapForwardLeft crossed the
        // zones point the other way.
        if peekActive, !zoomed {
            // The pager's bounds are the slot on screen: a tap left or
            // right of them is on a margin, and it turns toward that side
            // when a page shows there (not past either end of the book).
            let inPager = pagerScrollView.convert(point, from: rootView)
            let slot = pagerScrollView.bounds
            if inPager.x < slot.minX || inPager.x > slot.maxX,
               strip.spread(atContentX: inPager.x) != nil
                || spreadViews.values.contains(where: { $0.frame.contains(inPager) }) {
                session.turn(strip.turn(towardMarginOnLeft: inPager.x < slot.minX))
                return
            }
        }
        let width = max(rootView.bounds.width, 1)
        let frac = Double(point.x / width)
        let intent = tapIntent(frac: frac, tapForwardLeft: session.prefs.tapForwardLeft,
                               zoomed: zoomed)
        switch intent {
        case .next:
            session.turn(.next)
        case .previous:
            session.turn(.previous)
        case .toggleChrome:
            if !hidChrome { session.toggleChrome() }
        case .resetZoom:
            resetZoom(animated: true)
        case .none:
            break
        }
    }

    /// Pinch-in to the overview, judged on the absolute scale from where
    /// the pinch started — un-zooming a page (start > 1×) never opens it.
    @objc private func handleOverviewPinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            tapTracker.pinchBegan()
            pinchStartZoom = zoomScrollView.zoomScale
            overviewOpenedByPinch = false
        case .changed:
            guard !overviewOpenedByPinch, session.loadState == .ready,
                  pinchStartZoom <= 1.01,
                  pinchStartZoom * recognizer.scale <= Self.overviewPinchScale else { return }
            overviewOpenedByPinch = true
            withAnimation(.easeInOut(duration: 0.2)) { session.overviewPresented = true }
        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // A new touch starts with no content movement (see handleTap).
        if gestureRecognizer === tapStream {
            touchPannedContent = false
        }
        // Controls (a page's 再読み込み) handle their own taps.
        var view = touch.view
        while let current = view, current !== rootView {
            if current is UIControl { return false }
            view = current.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

// MARK: - Scrolling and zooming

extension ReaderPagerController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // The finger moved content (pager swipe or zoomed pan) — the touch
        // is a drag, so its touch-up must not also count as a tap. Chase
        // moves run under isApplyingLayout and never set this, so taps
        // landing on a decelerating strip still count.
        if !isApplyingLayout, !isSpuriousDrag, scrollView.isDragging, touchHasMoved,
           abs(scrollView.contentOffset.x - dragStartOffset.x) > Self.tapSlop
            || abs(scrollView.contentOffset.y - dragStartOffset.y) > Self.tapSlop {
            touchPannedContent = true
        }
        guard scrollView === pagerScrollView, !isApplyingLayout else { return }
        updateVisibleSpreads()
        PerfMonitor.shared?.checkReader()
        // The destination was told at release; the nearest spread crossing
        // under deceleration must not pull the session back before landing.
        guard !isSpuriousDrag, chase == nil, swipeTargetSpread == nil else { return }
        reportNearestSpread()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStartOffset = scrollView.contentOffset
        guard scrollView === pagerScrollView else { return }
        // A pan callback during a chase with no touch movement: synthetic
        // touch streams can start one when the strip moves programmatically
        // under a tap. It is not a finger taking hold of the strip.
        if chase != nil, !touchHasMoved {
            isSpuriousDrag = true
            return
        }
        isSpuriousDrag = false
        swipeTargetSpread = nil
        PerfMonitor.shared?.turningBegan()
        // The finger takes over a programmatic turn mid-flight: the session
        // already points at the chase target, so measure the hand-over
        // against it and pull the session back if the strip is short of it.
        if let target = chase?.target {
            let visual = visibleContentOffsetX
            stopChase()
            stopDeceleration()
            setPagerOffset(visual)
            dragStartOffset = CGPoint(x: visual, y: 0)
            reportedSpread = target
            reportNearestSpread()
        }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if scrollView === pagerScrollView {
            if isSpuriousDrag { return }
            let committed = commitPagerRelease(velocity: velocity,
                                               targetContentOffset: targetContentOffset)
            // Tell the session where the released swipe is heading now,
            // before the strip slides there: turns tapped during the slide
            // count from this target, not from the spread under the finger.
            if strip.count > 0, strip.pitch > 0, targetContentOffset.pointee.x.isFinite {
                let target = committed ?? strip.nearestSpread(atOffsetX: targetContentOffset.pointee.x)
                if target != reportedSpread {
                    swipeTargetSpread = target
                    reportSpread(target)
                }
            }
            notePerfSwipe(landingAt: targetContentOffset.pointee.x)
            return
        }
        guard scrollView === zoomScrollView, zoomed else { return }
        // Over-pull past a zoomed page's edge turns toward that edge
        // (manga: past the left edge = next).
        let x = scrollView.contentOffset.x
        let maxX = max(scrollView.contentSize.width - scrollView.bounds.width, 0)
        let rtl = session.prefs.direction == .rightToLeft
        let intent: TapIntent
        if x < -Self.edgeTurnDistance {
            intent = rtl ? .next : .previous
        } else if x > maxX + Self.edgeTurnDistance {
            intent = rtl ? .previous : .next
        } else {
            return
        }
        if session.prefs.haptics { edgeFeedback.impactOccurred() }
        // Let the drag finish before the zoom resets under it.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resetZoom(animated: false)
            self.session.turn(intent)
        }
    }

    /// Web commit rule for a released swipe (`PagerStrip.releaseSpread`):
    /// a deliberate drag of min(10% of a slot, 70 pt) or a flick whose
    /// projected end covers half a slot turns the page, where UIKit's own
    /// paging would need the drag past the slot's midpoint (or a fast
    /// enough flick). The pager stays `isPagingEnabled` — only the landing
    /// it chose is moved. When the rule does not commit, UIKit's choice
    /// stands. `velocity` is UIKit's, in points per millisecond.
    @discardableResult
    private func commitPagerRelease(velocity: CGPoint,
                                    targetContentOffset: UnsafeMutablePointer<CGPoint>) -> Int? {
        guard !zoomed, strip.count > 0, strip.pitch > 0,
              let spread = strip.releaseSpread(startOffsetX: dragStartOffset.x,
                                               offsetX: pagerScrollView.contentOffset.x,
                                               velocityX: velocity.x * 1000) else { return nil }
        targetContentOffset.pointee.x = strip.offsetX(of: spread)
        return spread
    }

    /// Opt-in measurement: a released swipe that lands on another spread
    /// is a page turn, timed from the release.
    private func notePerfSwipe(landingAt x: CGFloat) {
        guard let perf = PerfMonitor.shared, !zoomed, strip.count > 0, strip.pitch > 0 else { return }
        let from = strip.nearestSpread(atOffsetX: dragStartOffset.x)
        let to = strip.nearestSpread(atOffsetX: x)
        guard to != from else { return }
        perf.turnBegan(toSpread: to, at: CACurrentMediaTime(), input: .swipe)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === pagerScrollView else { return }
        if isSpuriousDrag {
            if !decelerate { isSpuriousDrag = false }
            return
        }
        guard !decelerate else { return }
        userScrollDidSettle()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === pagerScrollView else { return }
        isSpuriousDrag = false
        userScrollDidSettle()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard scrollView === pagerScrollView, chase == nil else { return }
        userScrollDidSettle()
    }

    private func reportNearestSpread() {
        guard strip.count > 0 else { return }
        reportSpread(strip.nearestSpread(atOffsetX: pagerScrollView.contentOffset.x))
    }

    /// Tell the session the reader is now at spread `s` (a swipe's release
    /// target, the midpoint it crossed, or the spread it landed on).
    private func reportSpread(_ s: Int) {
        guard s != reportedSpread else { return }
        reportedSpread = s
        session.engineDidChangeSpread(s, userInitiated: true)
        updatePriorities()
        updateAccessibility()
    }

    private func userScrollDidSettle() {
        guard strip.count > 0, chase == nil else { return }
        swipeTargetSpread = nil
        let s = strip.nearestSpread(atOffsetX: pagerScrollView.contentOffset.x)
        reportedSpread = s
        session.engineDidSettle(on: s)
        didSettleLocally()
        PerfMonitor.shared?.turningEnded()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        scrollView === zoomScrollView ? stripContainer : nil
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        guard scrollView === zoomScrollView else { return }
        tapTracker.pinchBegan()
        // Zoom always acts on a settled spread.
        if let target = chase?.target { finishChase(at: target) }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard scrollView === zoomScrollView else { return }
        syncZoomState()
        // Below 1× (a pinch toward the overview) `zoomed` stays false.
        if peekActive { updateCurtains() }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?,
                                 atScale scale: CGFloat) {
        guard scrollView === zoomScrollView else { return }
        syncZoomState()
        setResolutionFactor(DecodeMath.zoomResolutionFactor(forZoomScale: scale))
    }
}

// MARK: - Perf probe

/// What the opt-in perf monitor reads to decide that a turn's or an open's
/// spread is on screen: its page bitmaps are up and inside the viewport.
extension ReaderPagerController: PerfReaderProbe {
    var perfCurrentSpread: Int { focusSpread }

    func perfSpreadLoaded(_ s: Int) -> Bool {
        spreadViews[s]?.showsAllPages ?? false
    }

    func perfSpreadOnScreen(_ s: Int) -> Bool {
        guard let view = spreadViews[s], view.showsAllPages else { return false }
        return view.hasPage(inside: rootView.bounds, of: rootView)
    }
}

// MARK: - Supporting views

/// Root of the engine. In the landscape peek strip the pager is narrower
/// than the screen; touches in the side margins (where the neighbours
/// show) are routed to it so a swipe anywhere drives the strip.
final class ReaderRootView: UIView {
    weak var pager: UIView?
    var marginViews: [UIView] = []
    var routesMarginTouchesToPager = false

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard routesMarginTouchesToPager, let pager, let hit else { return hit }
        if hit === self || marginViews.contains(where: { $0 === hit }) { return pager }
        return hit
    }
}

/// The paging scroll view doubles as the pager's single VoiceOver element:
/// "ページ N / M", adjustable, three-finger scroll turns pages.
final class PagerScrollView: UIScrollView {
    var onAccessibilityTurn: ((TapIntent) -> Void)?
    var readingDirection: ReadingDirection = .rightToLeft

    override func accessibilityIncrement() {
        onAccessibilityTurn?(.next)
    }

    override func accessibilityDecrement() {
        onAccessibilityTurn?(.previous)
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let rtl = readingDirection == .rightToLeft
        let intent: TapIntent
        switch direction {
        case .next: intent = .next
        case .previous: intent = .previous
        // Content scrolling left reveals what lies to the left: the next
        // spread in a right-to-left book.
        case .left: intent = rtl ? .next : .previous
        case .right: intent = rtl ? .previous : .next
        default: return false
        }
        onAccessibilityTurn?(intent)
        return true
    }
}


/// Breaks the curtain display link's target retain cycle.
@MainActor
private final class PagerCurtainSyncProxy: NSObject {
    weak var owner: ReaderPagerController?

    init(owner: ReaderPagerController) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.syncCurtainsDuringSpring()
    }
}


/// Runs a closure when a Core Animation spring finishes.
private final class AnimationEnd: NSObject, CAAnimationDelegate {
    let done: () -> Void

    init(_ done: @escaping () -> Void) {
        self.done = done
    }

    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
        done()
    }
}
