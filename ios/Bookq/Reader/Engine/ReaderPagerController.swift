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
///  └ PageCurl.view         the turning pages, only while they turn
/// ```
///
/// Swipes are a real paging `UIScrollView`, so drag, momentum and the
/// rubber band are UIKit's own physics at the display's refresh rate.
/// Programmatic turns (taps, keys, VoiceOver) run a critically damped
/// spring on a display link instead of `setContentOffset(animated:)`: a
/// new tap re-targets the running spring without restarting it from rest,
/// so every tap of a burst lands one spread further and the strip never
/// stalls between them.
///
/// With `ReaderPreferences.paperPageTurn` on, pages turn as paper instead
/// (`PageCurl`): it draws them with the GPU over the strip, which waits
/// underneath, already where the pages lead, and is what is on screen as
/// soon as nothing moves. The strip still slides by itself where paper would
/// be wrong: with Reduce Motion, in the landscape strip that shows the
/// neighbouring pages, on, to and from a spread beside a long strip, in
/// portrait between the two pages of an opening, and where the GPU cannot run
/// the curl. Switched off, there is no `curl` and nothing of it runs.
///
/// All reading state lives in `ReaderSession`; this controller only reports
/// what the finger did and draws what it is told.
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

    let session: ReaderSession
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
    /// Those of them that were paper.
    private var paperTurns = 0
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
    /// Spread last reported to (or commanded by) the session.
    private var reportedSpread = 0
    /// Where a swipe was let go to land, until it does. The session is told
    /// at the release, so a turn made meanwhile counts from there and not
    /// from the spread the strip happens to be passing. A finger that
    /// catches the strip on its way keeps this until it drags the strip.
    private var landing: Int?
    private(set) var spreadViews: [Int: SpreadView] = [:]
    /// Not in use now. Internal for the tests, as the scroll views are.
    private(set) var spreadPool: [SpreadView] = []
    private var frameColor = UIColor(white: 0.12, alpha: 1)
    private var isCovered = false

    private struct Chase {
        var motion: PagerChase
        var lastTimestamp: CFTimeInterval?
        var target: Int { motion.target }
    }
    private var chase: Chase?
    private var displayLink: CADisplayLink?

    /// `ReaderPreferences.paperPageTurn` as the strip is laid out for it.
    private var paperPageTurn: Bool
    /// The turning pages; nil while they are switched off, until the GPU is
    /// ready to draw them, or where it cannot.
    private(set) var curl: PageCurl?
    /// Ready, but the strip was moving: takes over when it is at rest.
    private var nextCurl: PageCurl?
    /// No long strip next to the spread being read, as that is no sheet of
    /// paper, and nothing sliding: the finger may catch the strip on its way.
    private var paperFits = true
    /// Paper, but on one side of the spread being read is the other page of
    /// its opening (`slidesWithinOpening`): swipes to that side are the strip's.
    private var stripSharesSwipes = false
    /// Where on screen the tap was that is asking for a turn.
    private var tapHeight: CGFloat?
    #if DEBUG
    /// The pages in the air were sent by a command, not lifted by a finger.
    private var curlCommanded = false
    #endif

    private var zoomed = false
    private var resolutionFactor: CGFloat = 1
    private var pinchStartZoom: CGFloat = 1
    private var overviewOpenedByPinch = false

    let tapRecognizer = FingerTapRecognizer()
    /// Peek strip (#496): bands of the reader background over the screen
    /// beyond the two neighbours, where the pages two away (kept built for
    /// the next swipe) would otherwise show a sliver at each edge. Pages
    /// sliding in come out from under a band's edge instead of appearing.
    let leftCurtain = UIView()
    let rightCurtain = UIView()
    /// Kept for the bands: `apply(background:)` can run before the view
    /// loads (the host's make), and loading must not paint over it.
    private var canvas: UIColor = .black
    private let overviewPinchRecognizer = UIPinchGestureRecognizer()
    /// Down from the middle: the book is put away (`CloseSwipe`).
    private let closeRecognizer = UIPanGestureRecognizer()
    private let edgeFeedback = UIImpactFeedbackGenerator(style: .medium)
    /// Settable because a test cannot change the system's setting.
    var isReduceMotionEnabled: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    init(session: ReaderSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
        paperPageTurn = session.prefs.paperPageTurn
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
            curtain.backgroundColor = canvas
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
        pagerScrollView.takesSwipe = { [weak self] in self?.stripTakes($0) ?? true }
        stripContainer.addSubview(pagerScrollView)

        rootView.pager = pagerScrollView
        rootView.marginViews = [zoomScrollView, stripContainer]

        configureGestures()
        configureAccessibility()
        configureCurl()
        PerfMonitor.shared?.readerProbe = self
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let target = chase?.target { finishChase(at: target) }
        landCurl()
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
        _ = curl?.land()
        curl?.releaseTextures()
        for view in spreadViews.values { view.prepareForReuse() }
        for view in spreadPool { view.prepareForReuse() }
    }

    // MARK: - Host inputs

    func apply(background: ReaderBackground, tone: Tone = .white) {
        canvas = background.uiColor(on: tone)
        leftCurtain.backgroundColor = canvas
        rightCurtain.backgroundColor = canvas
        defer { curl?.setting = curlSetting }
        let color = Self.frameColor(for: canvas)
        guard color != frameColor else { return }
        frameColor = color
        for view in spreadViews.values { view.setFrameColor(color) }
        for view in spreadPool { view.setFrameColor(color) }
    }

    /// Paper and strip change places only in a layout pass, which has the
    /// strip at rest on a page.
    func apply(paperPageTurn on: Bool) {
        guard on != paperPageTurn else { return }
        paperPageTurn = on
        needsRebuild = true
        rootView.setNeedsLayout()
    }

    /// The overview or the settings sheet covers the pager: hide it from
    /// VoiceOver and give key focus back when it is uncovered.
    func setCovered(_ covered: Bool) {
        guard covered != isCovered else { return }
        isCovered = covered
        rootView.accessibilityElementsHidden = covered
        // The end face slides in over a last page that still gives.
        if covered, !session.endReached { landCurl() }
        if !covered, isViewLoaded, view.window != nil { becomeFirstResponder() }
    }

    /// Page frame shown before a bitmap lands: a shade off the background
    /// (lighter on dark, darker on white) so the page's place is visible.
    static func frameColor(for background: UIColor) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard background.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return UIColor(white: 0.12, alpha: 1)
        }
        let shift: CGFloat = (red + green + blue) / 3 > 0.5 ? -0.07 : 0.08
        return UIColor(red: red + shift, green: green + shift, blue: blue + shift, alpha: 1)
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
            return
        }
        if zoomed { resetZoom(animated: false) }
        let animate = animated && view.window != nil
            && !isReduceMotionEnabled() && !isStripHeld
        // Seen from the first frame of the turn. The other strips wait for
        // its end: they may be in sight, too.
        placeStrip(inSpread: spread, isCalled: true)
        guard animate else {
            jump(to: spread, reports: animated)
            return
        }
        if turnsAsPaper(to: spread) {
            startCurl(to: spread)
        } else {
            dropCurl()
            startChase(to: spread)
        }
    }

    /// A finger has the strip, which must not slide away under it. Not
    /// `isTracking`: a tap turns while the scroll view still counts its
    /// finger, and gating on that made every tap turn an instant cut. Nor
    /// `isDragging` alone: it is true until a released swipe has landed, and
    /// still true as a tap that slipped a little lifts. A page of paper that
    /// such a tap has lifted goes on by itself.
    var isStripHeld: Bool {
        guard !tapRecognizer.isReleasing else { return false }
        return pagerScrollView.isDragging && !pagerScrollView.isDecelerating
            || curl?.isDragging == true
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
        if let curl {
            curl.layoutChanged()
            // A strip on its way would stop between two pages: it is asked
            // again when it is there (`didSettleLocally`).
            if !curl.isActive, !pagerScrollView.isDragging, !pagerScrollView.isDecelerating {
                updateTurnStyle()
            }
        }
        // The page being read may have turned out to be a long strip, or not
        // to be one: another view shows it now.
        updateZoomLimit()
        updateAccessibility()
        session.pagesOnScreenChanged()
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
        if chase == nil, !pagerScrollView.isTracking, !pagerScrollView.isDecelerating,
           let page = work.spreads[safe: reportedSpread]?.first,
           peekSwitches(at: reportedSpread)
            || session.knownAspectRatio(ofPage: page) != nil && peekPitchDiffers(at: reportedSpread) {
            needsRebuild = true
            rebuildTarget = reportedSpread
            rootView.setNeedsLayout()
            session.preparePreviews()
        }
    }

    /// Resting on `s`, the neighbours should show and do not, or the other
    /// way round: a long strip has none.
    private func peekSwitches(at s: Int) -> Bool {
        geometry(for: layoutSize, focus: s).peek != peekActive
    }

    /// The peek strip still pages by the width of another page.
    private func peekPitchDiffers(at s: Int) -> Bool {
        peekActive && abs(geometry(for: layoutSize, focus: s).strip.pitch - strip.pitch) > 0.5
    }

    /// Not the running strip only: a regrouping also undoes a zoom.
    var isMoving: Bool { isSliding || zoomed }

    var isSliding: Bool {
        chase != nil || pagerScrollView.isDragging || pagerScrollView.isDecelerating
            || zoomScrollView.isZooming || zoomScrollView.isDragging
            || zoomScrollView.isDecelerating || isLongStripMoving
            || curl?.isActive == true
    }

    /// Nothing to look at yet counts as loading: a strip that is still to be
    /// built will ask for the pages on screen first.
    var isLoadingPagesOnScreen: Bool {
        guard !needsRebuild, let view = spreadViews[focusSpread] else { return true }
        return view.isAwaitingPages
    }

    func tellsFailure(ofPage idx: Int) -> Bool {
        spreadViews.values.contains { $0.tellsFailure(ofPage: idx) }
    }

    func previewsChanged() {
        for view in spreadViews.values { view.previewsArrived() }
    }

    func stopLoadingOtherPages() {
        for (s, view) in spreadViews where s != focusSpread { view.stopLoading() }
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
        let direction = session.direction
        let gutter = Self.gutter(scale: view.traitCollection.displayScale)
        if session.prefs.landscapePeek, size.width >= size.height,
           work?.pageMode == .single, count > 1, work?.longStrip(inSpread: spread) == nil,
           let page = session.placement(ofSpread: spread, in: size) {
            let pitch = min(page.size.width, size.width) + gutter
            let left = SpreadView.margin(beside: pitch - gutter, in: size.width,
                                         scale: session.displayScale)
            return Geometry(
                strip: PagerStrip(count: count, pitch: pitch, direction: direction),
                pagerFrame: CGRect(x: left - gutter / 2, y: 0,
                                   width: pitch, height: size.height),
                inset: gutter / 2, peek: true)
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
        let settlingTurn = curl?.land() != nil || chase != nil
        stopChase()
        layoutSize = size
        needsRebuild = false
        if zoomScrollView.zoomScale != 1 { zoomScrollView.setZoomScale(1, animated: false) }
        syncZoomState()

        let count = session.work?.spreads.count ?? 0
        let target = min(max(requested, 0), max(count - 1, 0))
        let g = geometry(for: size, focus: target)

        isApplyingLayout = true
        zoomScrollView.transform = .identity   // a frame means nothing under another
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
        if isClosing { followCloseSwipe() }

        for view in spreadViews.values { recycle(view) }
        spreadViews.removeAll()
        reportedSpread = target
        updateVisibleSpreads()
        fillPool()
        updateCurtains()
        updateZoomLimit()
        updateAccessibility()
        layoutCurl()
        updateTurnStyle()
        session.pagesOnScreenChanged()
        if settlingTurn { session.engineDidSettle(on: target) }
        if let monitor = PerfMonitor.shared {
            // The new spread views place their pages later in this layout
            // pass; until then every page frame is .zero and nothing is
            // "on screen". A page already in memory was drawn by
            // `configure` above and no later callback looks again, so place
            // the pages first — or a warm open would end at the first turn,
            // or time out. Same pass either way: the frame shown is the same.
            pagerScrollView.layoutIfNeeded()
            monitor.checkReader()
            monitor.stripRested()
        }
    }

    private func slotFrame(_ s: Int) -> CGRect {
        CGRect(x: strip.offsetX(of: s), y: 0, width: strip.pitch, height: layoutSize.height)
    }

    /// Where the strip is on screen, in spreads (2.4: 40% of the way from
    /// spread 2 to 3). The tests follow a turn by it.
    var stripPosition: CGFloat {
        strip.spreadPosition(atOffsetX: pagerScrollView.contentOffset.x)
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
        guard let page = session.placement(ofSpread: s, in: layoutSize) else { return strip.pitch }
        if isStrip(s) { return layoutSize.width + 2 * pageInset }
        let width = page.size.width + 2 * pageInset
        peekWidths[s] = width
        return width
    }

    /// Distance between the centres of spreads `s` and `s + 1`; past either
    /// end of the book, where the strip only bounces, the uniform one.
    private func peekStep(after s: Int) -> CGFloat {
        guard s >= 0, s + 1 < strip.count else { return strip.pitch }
        // A long strip is never a neighbour: a whole screen away.
        if isStrip(s) || isStrip(s + 1) { return layoutSize.width + 2 * pageInset }
        return (peekWidth(s) + peekWidth(s + 1)) / 2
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
    private func updateCurtains() {
        let atOneX = abs(zoomScrollView.zoomScale - 1) <= 0.01
        let position = strip.spreadPosition(atOffsetX: pagerScrollView.contentOffset.x)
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
            placement: session.placement(ofSpread: s, in: session.viewport),
            requests: pages.map { session.pageRequest($0) },
            pageNumbers: pages.map { session.chapterLocalPageNumber(ofPage: $0) },
            strip: session.stripContent(ofSpread: s))
        let style = SpreadView.Style(horizontalInset: pageInset, frameColor: frameColor,
                                     displayScale: session.displayScale)
        view.onDisplay = { [weak self] page in
            guard let self, let curl = self.curl else { return }
            if self.isEmptied(page) { curl.pageEmptied(page) } else { curl.pageChanged(page) }
        }
        view.configure(content, style: style, pipeline: session.pipeline,
                       priority: priority(for: s),
                       preview: { [weak self] in self?.session.previewImage(ofPage: $0) },
                       onLoading: { [weak self] in
                           guard let self, s == self.focusSpread else { return }
                           self.session.pagesOnScreenChanged()
                       },
                       onFailureChange: { [weak self] in self?.updateAccessibility() }
        ) { [weak self] page, ratio, laidOut in
            self?.session.pageDidLoad(page, aspectRatio: ratio, laidOutAs: laidOut)
            PerfMonitor.shared?.checkReader()
        }
        view.stripView?.delegate = self
        if s == focusSpread, resolutionFactor > 1 { view.setResolutionFactor(resolutionFactor) }
    }

    private func recycle(_ view: SpreadView) {
        view.prepareForReuse()
        view.removeFromSuperview()
        if spreadPool.count < Self.mostSpreads { spreadPool.append(view) }
    }

    /// As many as there are at once: between two spreads, those and two on
    /// either side (`PagerStrip.materializedSpreads`).
    private static let mostSpreads = 6

    /// Makes the views a turn will need while the strip is built. At the first
    /// spread only half of them are in use, and the others were made during
    /// the first turns, out of their slides. Any of them can come to show a
    /// pair of pages, whatever it shows now.
    private func fillPool() {
        while spreadViews.count + spreadPool.count < min(strip.count, Self.mostSpreads) {
            spreadPool.append(SpreadView())
        }
        let pages = session.work?.pageMode == .single ? 1 : 2
        for view in spreadViews.values { view.makeReady(forPages: pages) }
        for view in spreadPool { view.makeReady(forPages: pages) }
    }

    /// The spread the reader is on or heading to.
    var focusSpread: Int { chase?.target ?? reportedSpread }

    /// The focused spread's pages load first; off-screen neighbours wait
    /// behind them so they never steal the network from the visible page.
    private func priority(for s: Int) -> ImagePriority {
        s == focusSpread ? .high : .normal
    }

    private func updatePriorities() {
        for (s, view) in spreadViews { view.setPriority(priority(for: s)) }
        updateZoomLimit()
        session.pagesOnScreenChanged()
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

    /// `reports`: the session takes this for a turn that slides, and waits
    /// to hear of its end.
    private func jump(to spread: Int, reports: Bool) {
        stopChase()
        dropCurl()
        stopDeceleration()
        setPagerOffset(strip.offsetX(of: spread))
        reportedSpread = spread
        if reports { session.engineDidSettle(on: spread) }
        didSettleLocally()
        PerfMonitor.shared?.checkReader()
    }

    /// Engine-side housekeeping once the strip rests on `reportedSpread`.
    private func didSettleLocally() {
        placeStrips()
        updatePriorities()
        updateAccessibility()
        adoptCurl()
        updateTurnStyle()
        if peekSwitches(at: reportedSpread) || peekPitchDiffers(at: reportedSpread) {
            layoutStrip(size: layoutSize, target: reportedSpread)
        } else if peekActive {
            remeasurePeekStrip()
        }
        PerfMonitor.shared?.stripRested()
    }

    /// The paper only: a slide goes on under a sheet over the reader.
    private func landCurl() {
        if let target = curl?.land() { curlRested(on: target) }
    }

    // MARK: - Turning pages (PageCurl)

    /// The same for a turn that goes on in another way: its end is told.
    private func dropCurl() {
        guard curl?.land() != nil else { return }
        #if DEBUG
        curlCommanded = false
        #endif
    }

    /// Pages turn as paper, by finger and by command.
    var curlsPages: Bool {
        curl != nil && paperFits && !peekActive && !isReduceMotionEnabled()
    }

    /// Portrait shows an open book one page at a time. From the one page of an
    /// opening to the other no sheet is turned: the strip slides, as the eye
    /// would move on.
    private func slidesWithinOpening(from spread: Int, to other: Int) -> Bool {
        layoutSize.width < layoutSize.height
            && session.work?.isOneOpening(spread, other) == true
    }

    /// Where both the paper and the strip take swipes, this one is the
    /// strip's: it leads to the other page of the opening, or the strip is on
    /// its way already. One of the two begins for a finger, never both.
    func stripTakes(_ pan: UIPanGestureRecognizer) -> Bool {
        guard curlsPages, isStripAtRest else { return true }
        // See `gestureRecognizerShouldBegin` for the two.
        let moved = pan.translation(in: rootView)
        let heading = moved == .zero ? pan.velocity(in: rootView) : moved
        guard heading.x != 0, abs(heading.y) <= abs(heading.x) * PageCurl.steepestDrag else { return false }
        let forward = (heading.x > 0) == (strip.direction == .rightToLeft)
        return slidesWithinOpening(from: reportedSpread, to: reportedSpread + (forward ? 1 : -1))
    }

    private var isStripAtRest: Bool {
        chase == nil && landing == nil && !pagerScrollView.isDragging && !pagerScrollView.isDecelerating
    }

    /// Not while the strip slides, which goes on to the next target, nor over
    /// a long strip, nor within an opening.
    private func turnsAsPaper(to spread: Int) -> Bool {
        guard curlsPages, chase == nil, !isStrip(spread),
              !slidesWithinOpening(from: focusSpread, to: spread) else { return false }
        let from = focusSpread
        return abs(spread - from) > CurlBook.maxSteps
            || !(min(from, spread)...max(from, spread)).contains(where: isStrip)
    }

    /// A finger drawn across the page turns it, one way or the other.
    var swipesTurnPages: Bool {
        pagerScrollView.isScrollEnabled || curl?.pan.isEnabled == true
    }

    private func configureCurl() {
        if paperPageTurn { makeCurl() }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appWillResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(memoryIsShort),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(reduceMotionChanged),
                           name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    /// The first time, the GPU's driver compiles the shaders, which can take
    /// longer than a frame: never on the main thread. Pages slide until it is
    /// done — in practice, while the book still loads.
    private func makeCurl() {
        Task { [weak self] in
            let pipelines = await Task.detached(priority: .userInitiated) {
                CurlPipelines.shared
            }.value
            // Switched off, or on twice, while it took its time?
            guard let self, let pipelines, self.paperPageTurn,
                  self.curl == nil, self.nextCurl == nil else { return }
            self.nextCurl = PageCurl(renderer: CurlRenderer(pipelines: pipelines), host: self)
            self.adoptCurl()
        }
    }

    /// Switched off: the strip has the swipes back and nothing of the paper
    /// stays. Only called with no page in the air.
    private func removeCurl() {
        nextCurl = nil
        guard let curl else { return }
        curl.view.removeFromSuperview()
        rootView.removeGestureRecognizer(curl.pan)
        self.curl = nil
    }

    /// The GPU must not be used in the background, and what the app
    /// switcher shows should be a page, not half a turn.
    @objc private func appWillResignActive() { landCurl() }

    /// Pages that arrived in the meantime have no texture yet: the GPU does
    /// no work for an app in the background.
    @objc private func appDidBecomeActive() {
        if curlsPages { curl?.rest(at: reportedSpread) }
    }

    @objc private func memoryIsShort() { curl?.releaseTextures() }

    /// See `apply(paperPageTurn:)`.
    @objc private func reduceMotionChanged() {
        guard curl != nil else { return }
        needsRebuild = true
        rootView.setNeedsLayout()
    }

    private var curlSetting: PageCurl.Setting {
        PageCurl.Setting(size: layoutSize, direction: strip.direction,
                         gap: ReaderSession.pageGap(scale: session.displayScale),
                         background: CurlColour(canvas), frame: CurlColour(frameColor),
                         paper: .paper(session.tone))
    }

    /// Never under a finger or a slide: the strip would stop where it is,
    /// between two pages.
    private func adoptCurl() {
        guard let made = nextCurl, chase == nil, !pagerScrollView.isTracking,
              !pagerScrollView.isDragging, !pagerScrollView.isDecelerating else { return }
        nextCurl = nil
        made.pan.delegate = self
        rootView.addSubview(made.view)
        rootView.addGestureRecognizer(made.pan)
        curl = made
        guard layoutSize != .zero else { return }
        layoutCurl()
        updateTurnStyle()
    }

    /// Part of every layout pass: paper or none, as the setting has it, and
    /// the book as it lies open on the new strip.
    private func layoutCurl() {
        guard paperPageTurn else { return removeCurl() }
        guard let curl else { return nextCurl == nil ? makeCurl() : adoptCurl() }
        curl.view.frame = CGRect(origin: .zero, size: layoutSize)
        curl.setting = curlSetting
        // Among double spreads a single page is on two sheets (`CurlBook`).
        let spreads = session.work?.spreads ?? []
        let singles = session.work?.pageMode == .spread
            ? spreads.indices.filter { spreads[$0].count == 1 } : []
        curl.open(count: spreads.count, at: reportedSpread, shared: Set(singles))
    }

    /// Who gets the swipes: the paper, the strip, each those to one side
    /// (`stripTakes`), or — zoomed, and while a finger is taking the book
    /// away — neither.
    private func updateTurnStyle() {
        #if DEBUG
        defer { if Self.turnProbe { updateAccessibility() } }
        #endif
        guard curl != nil else {
            pagerScrollView.isScrollEnabled = !zoomed && !isClosing
            return
        }
        let fits = chase == nil && !(focusSpread - 1...focusSpread + 1).contains(where: isStrip)
        // The strip keeps a finger that is on it already.
        let shares = [-1, 1].contains { slidesWithinOpening(from: focusSpread, to: focusSpread + $0) }
        let isFree = !pagerScrollView.isTracking || tapRecognizer.isReleasing
        if !fits || isFree { paperFits = fits }
        if shares || isFree { stripSharesSwipes = shares }
        pagerScrollView.isScrollEnabled = !zoomed && !isClosing && (!curlsPages || stripSharesSwipes)
        curl?.pan.isEnabled = !zoomed && !isClosing && curlsPages
        if curlsPages { curl?.rest(at: reportedSpread) }
    }

    private func startCurl(to spread: Int) {
        guard let curl else { return }
        landing = nil
        stopDeceleration()
        #if DEBUG
        if curl.isActive { slowTurn = false }   // `-uitestSlowFirstTurn`
        curlCommanded = true
        #endif
        PerfMonitor.shared?.stripMoved()
        curl.timeScale = chaseTimeScale
        curl.rest(at: reportedSpread)   // the book may lie open where it was last used
        let turns = curl.turn(to: spread, at: tapHeight)
        // The strip waits under the pages, already where they lead, so the
        // pages there load first.
        setPagerOffset(strip.offsetX(of: spread))
        reportedSpread = spread
        updatePriorities()
        updateTurnStyle()
        // The first frame is out already, not in a display link's callback.
        PerfMonitor.shared?.checkReader()
        if !turns { curlRested(on: spread) }
    }

    // MARK: - Programmatic turns (spring chase)

    private func startChase(to spread: Int) {
        #if DEBUG
        if chase != nil { slowTurn = false }   // `-uitestSlowFirstTurn`
        #endif
        PerfMonitor.shared?.stripMoved()
        landing = nil
        stopDeceleration()
        var state = chase ?? Chase(motion: PagerChase(target: spread), lastTimestamp: nil)
        state.motion.retarget(spread)
        let position = Double(stripPosition)
        let start = PagerSpring.start(from: position, to: spread)
        if start != position {
            setPagerOffset(offsetX(atPosition: CGFloat(start)))
            state.motion.restart()
        }
        chase = state
        updatePriorities()
        updateTurnStyle()
        startDisplayLink()
    }

    fileprivate func chaseStep(_ link: CADisplayLink) {
        guard var state = chase, strip.pitch > 0 else {
            stopChase()
            return
        }
        // A tap on the pager mid-slide starts UIKit's own paging snap toward
        // the page nearest then (often the one being left). Left running,
        // it fought the slide and, outlasting it, dragged the strip back —
        // the session followed (`reportNearestSpread`) and the tap's turn
        // was undone. The slide owns the strip while it runs.
        stopDeceleration()
        let now = link.timestamp
        let previous = state.lastTimestamp ?? (now - link.duration)
        state.lastTimestamp = now
        let target = Double(strip.offsetX(of: state.target))
        // Exact step of a critically damped spring (BookqCore, tested):
        // stable at any frame rate, a hitch is clamped to one 1/30 s step,
        // and it settles without oscillating around the target spread. The
        // state is the spring's own, never the pixel-rounded offset read
        // back (`PagerChase`).
        guard let offset = state.motion.step(offset: Double(pagerScrollView.contentOffset.x),
                                             targetOffset: target,
                                             dt: (now - previous) * chaseTimeScale) else {
            finishChase(at: state.target)
            PerfMonitor.shared?.checkReader(during: link)
            return
        }
        chase = state
        setPagerOffset(CGFloat(offset))
        // This frame's move is shown with the frame this callback prepares.
        PerfMonitor.shared?.checkReader(during: link)
    }

    private func finishChase(at spread: Int) {
        stopChase()
        stopDeceleration()   // a paging snap must not move it on afterwards
        setPagerOffset(strip.offsetX(of: spread))
        reportedSpread = spread
        #if DEBUG
        slidTurns += 1
        #endif
        session.engineDidSettle(on: spread)
        didSettleLocally()
    }

    /// Nothing carries the strip on any more: no turn, no released swipe.
    private func stopChase() {
        landing = nil
        chase = nil
        displayLink?.invalidate()
        displayLink = nil
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(owner: self),
                                 selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120,
                                                        preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    // MARK: - Zoom

    private func syncZoomState() {
        let isZoomedNow = zoomScrollView.zoomScale > 1.01
        zoomScrollView.isScrollEnabled = isZoomedNow
        guard isZoomedNow != zoomed else { return }
        zoomed = isZoomedNow
        updateTurnStyle()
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
                    guard let self else { return false }
                    if !self.session.spentOnWaking() { self.session.toggleChrome() }
                    return true
                }
            },
            UIAccessibilityCustomAction(name: "ページ一覧") { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    if self.session.spentOnWaking() { return true }
                    guard self.session.loadState == .ready else { return false }
                    self.session.overviewPresented = true
                    return true
                }
            },
            UIAccessibilityCustomAction(name: "再読み込み") { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return false }
                    if self.session.spentOnWaking() { return true }
                    return self.spreadViews[self.reportedSpread]?.retryFailedPages() ?? false
                }
            },
        ]
        updateAccessibility()
    }

    func updateAccessibility() {
        pagerScrollView.readingDirection = session.direction
        let counter = session.counterText
        pagerScrollView.accessibilityLabel = counter.isEmpty ? "ページ" : "ページ \(counter)"
        // Zoom is announced too: a swipe pans instead of turning while it
        // lasts. The UI tests read this to see that a pinch zoomed.
        var parts = [session.chapterTitle, zoomed ? "拡大中" : nil, session.stripDepthText]
        // One element stands for the whole pager, so the words in a page's
        // place are heard only here.
        parts += spreadViews[focusSpread]?.failureNotes ?? []
        #if DEBUG
        // `-uitestTurnProbe` (Debug only): how many programmatic turns
        // slid to rest, for the UI test that pins tap turns to a slide, and
        // how many of them were paper. `style:` is how the next one goes.
        if Self.turnProbe {
            parts += ["style:\(curlsPages ? "paper" : "strip")",
                      "paper:\(paperTurns)", "slid:\(slidTurns)"]
        }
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
    private var chaseTimeScale: Double { slowTurn ? 0.3 : 1 }
    #else
    private var chaseTimeScale: Double { 1 }
    #endif

    private func accessibilityTurn(_ intent: TapIntent) {
        guard !session.spentOnWaking(), session.loadState == .ready else { return }
        session.turn(intent)
        updateAccessibility()
        // The end face speaks for itself.
        guard !session.endReached else { return }
        UIAccessibility.post(notification: .pageScrolled,
                             argument: pagerScrollView.accessibilityLabel)
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let rtl = session.direction == .rightToLeft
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
        keyTurn(session.direction == .rightToLeft ? .next : .previous)
    }

    @objc private func keyRightArrow() {
        keyTurn(session.direction == .rightToLeft ? .previous : .next)
    }

    @objc private func keyNextPage() { keyTurn(.next) }

    @objc private func keyPreviousPage() { keyTurn(.previous) }

    private func keyTurn(_ intent: TapIntent) {
        guard !session.spentOnWaking(), readingKeysActive else { return }
        session.turn(intent)
    }

    @objc private func keyChapterStart() {
        guard !session.spentOnWaking(), readingKeysActive else { return }
        session.goToChapterStart()
    }

    @objc private func keyChapterEnd() {
        guard !session.spentOnWaking(), readingKeysActive else { return }
        session.goToChapterEnd()
    }

    @objc private func keyOverview() {
        guard !session.spentOnWaking(), session.loadState == .ready,
              !session.settingsPresented else { return }
        let open = !session.overviewPresented
        withAnimation(.easeInOut(duration: 0.2)) { session.overviewPresented = open }
    }

    @objc private func keyEscape() {
        guard !session.spentOnWaking() else { return }
        if session.overviewPresented {
            withAnimation(.easeInOut(duration: 0.2)) { session.overviewPresented = false }
            return
        }
        guard !session.settingsPresented else { return }
        onClose()
    }

    @objc private func keyToggleChrome() {
        guard !session.spentOnWaking(), readingKeysActive else { return }
        session.toggleChrome()
    }
}

// MARK: - Gestures

extension ReaderPagerController: UIGestureRecognizerDelegate {
    private func configureGestures() {
        tapRecognizer.onTap = { [weak self] in self?.handleTap(landed: $0, lifted: $1) }
        tapRecognizer.isZoomed = { [weak self] in self?.zoomed ?? false }
        tapRecognizer.stopsContent = { [weak self] in self?.currentStripView?.fingerLands() ?? false }
        tapRecognizer.delegate = self
        rootView.addGestureRecognizer(tapRecognizer)

        overviewPinchRecognizer.addTarget(self, action: #selector(handleOverviewPinch(_:)))
        overviewPinchRecognizer.cancelsTouchesInView = false
        overviewPinchRecognizer.delaysTouchesEnded = false
        overviewPinchRecognizer.delegate = self
        rootView.addGestureRecognizer(overviewPinchRecognizer)

        closeRecognizer.addTarget(self, action: #selector(handleCloseSwipe(_:)))
        closeRecognizer.maximumNumberOfTouches = 1
        closeRecognizer.cancelsTouchesInView = false
        closeRecognizer.delaysTouchesEnded = false
        closeRecognizer.delegate = self
        rootView.addGestureRecognizer(closeRecognizer)
    }

    /// Up and down belong to an enlarged page and to a long strip, and a page
    /// that a finger is turning is not dropped halfway.
    private var canSwipeToClose: Bool {
        !zoomed && !zoomScrollView.isZooming && zoomScrollView.zoomScale == 1
            && !isStripHeld && currentStripView == nil && !isStrip(session.currentSpread)
    }

    /// A finger is taking the book away. No other one turns its pages meanwhile;
    /// a second one may still make it a pinch.
    private var isClosing: Bool {
        closeRecognizer.state == .began || closeRecognizer.state == .changed
    }

    private func followCloseSwipe() {
        let y = closeRecognizer.translation(in: rootView).y
        zoomScrollView.transform = CGAffineTransform(translationX: 0, y: max(y, 0))
    }

    /// The page comes along with the finger; let go too early, it goes back.
    @objc private func handleCloseSwipe(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            // It takes a settled spread along.
            if let target = chase?.target ?? landing { finishChase(at: target) }
            updateTurnStyle()
            landCurl()
            followCloseSwipe()
        case .changed:
            followCloseSwipe()
        case .ended where CloseSwipe.closes(moved: pan.translation(in: rootView),
                                            velocity: pan.velocity(in: rootView),
                                            height: rootView.bounds.height):
            // The page stays where it was let go: the reader leaves from there.
            onClose()
        default:
            updateTurnStyle()
            putPageBack()
        }
    }

    private func putPageBack() {
        guard !zoomScrollView.transform.isIdentity else { return }
        guard !isReduceMotionEnabled() else {
            zoomScrollView.transform = .identity
            return
        }
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 1,
                       initialSpringVelocity: 0, options: .allowUserInteraction) {
            self.zoomScrollView.transform = .identity
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = curl?.pan, gestureRecognizer === pan { return !stripTakes(pan) }
        guard gestureRecognizer === closeRecognizer else { return true }
        // Of a quick swipe UIKit knows the way so far but no speed yet (0, 0),
        // of a slow one the speed but no way.
        let moved = closeRecognizer.translation(in: rootView)
        let finger = closeRecognizer.location(in: rootView)
        return canSwipeToClose
            && CloseSwipe.begins(at: CGPoint(x: finger.x - moved.x, y: finger.y - moved.y),
                                 width: rootView.bounds.width,
                                 heading: moved == .zero ? closeRecognizer.velocity(in: rootView) : moved)
    }

    /// Every zone acts on touch-up with no wait (there is no double tap to
    /// wait for). Zoomed, the edges do nothing and the centre goes back to
    /// 1× (`tapIntent`).
    private func handleTap(landed: CGPoint, lifted: CGPoint) {
        guard session.loadState == .ready else { return }
        // A short flick can stay inside the tap's movement tolerance while
        // the pager already pages: the swipe is the gesture, not a tap.
        guard !isFlicking(at: lifted) else { return }
        // It caught the strip on its way somewhere: count from there.
        if let landing { report(landing) }
        currentStripView?.tapped()
        // A page is turned where it was touched.
        tapHeight = landed.y
        defer { tapHeight = nil }
        // Landscape single page: a tap on a neighbour showing in a margin
        // goes to that neighbour, whatever the zones say there (main's
        // "tap the page you see"). Part of each margin lies in the centre
        // zone, and with the direction and tapForwardLeft crossed the
        // zones point the other way.
        if peekActive, !zoomed {
            // The pager's bounds are the slot on screen: a tap left or
            // right of them is on a margin, and it turns toward that side
            // when a page shows there (not past either end of the book).
            let point = rootView.convert(landed, to: pagerScrollView)
            let slot = pagerScrollView.bounds
            if point.x < slot.minX || point.x > slot.maxX,
               strip.spread(atContentX: point.x) != nil
                || spreadViews.values.contains(where: { $0.frame.contains(point) }) {
                session.turn(strip.turn(towardMarginOnLeft: point.x < slot.minX))
                return
            }
        }
        let width = max(rootView.bounds.width, 1)
        let frac = Double(landed.x / width)
        switch tapIntent(frac: frac, tapForwardLeft: session.prefs.tapForwardLeft,
                         zoomed: zoomed) {
        case .next:
            session.turn(.next)
        case .previous:
            session.turn(.previous)
        case .toggleChrome:
            session.toggleChrome()
        case .resetZoom:
            resetZoom(animated: true)
        case .none:
            break
        }
    }

    /// The finger that lifts at `point` is flicking the content. A fast
    /// flick can page before its content has travelled `tapSlop` (the pan's
    /// start hysteresis eats the first points). A finger that merely
    /// catches a decelerating strip has ~0 velocity, so such a tap still
    /// counts, and so does one beside the finger that flicks.
    private func isFlicking(at point: CGPoint) -> Bool {
        [pagerScrollView.panGestureRecognizer, zoomScrollView.panGestureRecognizer, curl?.pan].contains {
            $0?.isFlicked(along: \.x, byFingerAt: point, in: rootView) == true
        } || currentStripView?.scrollView.panGestureRecognizer
            .isFlicked(along: \.y, byFingerAt: point, in: rootView) == true
    }

    /// Pinch-in to the overview, judged on the absolute scale from where
    /// the pinch started — un-zooming a page (start > 1×) never opens it.
    @objc func handleOverviewPinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            tapRecognizer.pinchBegan()
            // Cancels it: the page goes back.
            closeRecognizer.isEnabled = false
            closeRecognizer.isEnabled = true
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
        if isClosing, gestureRecognizer !== overviewPinchRecognizer { return false }
        // A drag turns the page wherever it begins.
        if gestureRecognizer === curl?.pan { return true }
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

// MARK: - The turning pages

extension ReaderPagerController: PageCurlHost {
    /// Exactly where `SpreadView` puts the pages when this spread is the one
    /// on screen; nil for a long strip.
    func curlSpread(_ s: Int) -> LeafLayout.Spread? {
        guard !isStrip(s), let pages = session.work?.spreads[safe: s],
              let placement = session.placement(ofSpread: s, in: session.viewport) else { return nil }
        return .init(pages: pages, frames: SpreadView.frames(
            of: placement, in: CGRect(origin: .zero, size: layoutSize), scale: session.displayScale))
    }

    func curlPicture(ofPage page: Int) -> CurlPicture? {
        guard let s = session.work?.idxToSpread[safe: page], !isStrip(s),
              let i = session.work?.spreads[safe: s]?.firstIndex(of: page),
              let frame = session.placement(ofSpread: s, in: session.viewport)?.pages[safe: i]?.frame.size,
              // Decoded larger for the zoom, not for a turn.
              resolutionFactor == 1 || s != focusSpread
        else { return nil }
        if let shown = spreadViews.values.lazy
            .compactMap({ $0.picture(ofPage: page, in: frame) }).first { return shown }
        if isEmptied(page) { return nil }
        // What the page's own view would begin with (`PageImageView.load`).
        guard let request = session.pageRequest(page) else { return nil }
        let pipeline = session.pipeline
        func picture(_ image: UIImage, _ crop: PageCrop?, _ kind: PageImageView.Kind) -> CurlPicture {
            PageImageView.picture(image, showing: crop, of: kind, for: request.target, in: frame)
        }
        if let own = pipeline.cached(request) {
            return picture(own.image, own.crop == request.target.crop ? own.crop : nil, .page)
        }
        if let standIn = pipeline.cachedStandIn(for: request) {
            return picture(standIn.image, standIn.crop, .page)
        }
        if let thumbnail = pipeline.cachedPlaceholder(forPage: request.url, on: request.tone) {
            return picture(thumbnail.image, .whole, .thumbnail)
        }
        return session.previewImage(ofPage: page).map { picture($0, .whole, .preview) }
    }

    /// The page has failed and there is nothing to show of it: its frame is
    /// empty, whatever small picture the caches still have.
    private func isEmptied(_ page: Int) -> Bool {
        spreadViews.values.contains { $0.isEmptied(ofPage: page) }
    }

    func curlLifts(from spread: Int, forward: Bool) -> Bool {
        !slidesWithinOpening(from: spread, to: spread + (forward ? 1 : -1))
    }

    func curlWillFollowFinger() {
        session.engineWillBeginDragging()
        PerfMonitor.shared?.stripMoved()
    }

    func curlFollowedFinger() {
        guard let curl else { return }
        tapRecognizer.fingerDragged(at: curl.pan.location(in: rootView))
    }

    func curlReleased(pastEnd: Bool) {
        // Next to a long strip the next swipe is the strip's, even if this
        // page is still coming down.
        updateTurnStyle()
        // As with the strip, once the drag is over.
        guard pastEnd else { return }
        Task { @MainActor [weak self] in self?.session.turn(.next, pastStrip: true) }
    }

    func curlTurned(to spread: Int) {
        setPagerOffset(strip.offsetX(of: spread))
        guard spread != reportedSpread else { return }
        reportedSpread = spread
        session.engineDidChangeSpread(spread, userInitiated: true)
        updatePriorities()
        updateAccessibility()
    }

    func curlRested(on spread: Int) {
        reportedSpread = spread
        #if DEBUG
        if curlCommanded {
            slidTurns += 1
            paperTurns += 1
        }
        curlCommanded = false
        #endif
        spreadViews[spread]?.finishFades()
        session.engineDidSettle(on: spread)
        didSettleLocally()
    }
}

// MARK: - Scrolling and zooming

extension ReaderPagerController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // The finger moved content (pager swipe or zoomed pan) — the touch
        // is a drag, so its touch-up must not also count as a tap. Chase
        // moves run under isApplyingLayout and never get here, so taps
        // landing on a decelerating strip still count.
        if !isApplyingLayout, scrollView.isDragging, !scrollView.isDecelerating,
           abs(scrollView.contentOffset.x - dragStartOffset.x) > Self.tapSlop
            || abs(scrollView.contentOffset.y - dragStartOffset.y) > Self.tapSlop {
            tapRecognizer.fingerDragged(at: scrollView.panGestureRecognizer.location(in: rootView))
            if scrollView === pagerScrollView { landing = nil }
        }
        guard scrollView === pagerScrollView, !isApplyingLayout else { return }
        updateVisibleSpreads()
        PerfMonitor.shared?.checkReader()
        guard chase == nil, landing == nil else { return }
        reportNearestSpread()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStartOffset = scrollView.contentOffset
        guard scrollView === pagerScrollView else { return }
        // One that tapped a moving strip is told of here only as it lifts,
        // after its turn has set out: that turn keeps the strip.
        let isHeld = !tapRecognizer.isReleasing
        // Before the hand-over below, which is no turn back.
        if isHeld {
            dropCurl()
            session.engineWillBeginDragging()
        }
        PerfMonitor.shared?.stripMoved()
        // The finger takes over a programmatic turn mid-flight: the session
        // already points at the chase target, so measure the hand-over
        // against it and pull the session back if the strip is short of it.
        // The target stands (`landing`) until the finger drags: it may only
        // be tapping.
        if isHeld, let target = chase?.target {
            stopChase()
            reportedSpread = target
            reportNearestSpread()
            landing = target
        }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if scrollView === pagerScrollView {
            commitPagerRelease(velocity: velocity, targetContentOffset: targetContentOffset)
            if isReleasedPastTheEnd {
                // Once the drag is over: the strip may grow for the turn,
                // and the landing above is one of the strip as it is.
                Task { @MainActor [weak self] in self?.session.turn(.next, pastStrip: true) }
            }
            return
        }
        guard scrollView === zoomScrollView, zoomed else { return }
        // Over-pull past a zoomed page's edge turns toward that edge
        // (manga: past the left edge = next).
        let x = scrollView.contentOffset.x
        let maxX = max(scrollView.contentSize.width - scrollView.bounds.width, 0)
        let rtl = session.direction == .rightToLeft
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
    /// stands — unless the finger only caught a strip on its way, which then
    /// goes on. The session hears of the landing here, ahead of the strip.
    /// `velocity` is UIKit's, in points per millisecond.
    private func commitPagerRelease(velocity: CGPoint,
                                    targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // A tap has already sent the strip on (`handleTap` runs before the
        // scroll view sees the touch end): this release decides nothing.
        guard chase == nil, !zoomed, strip.count > 0, strip.pitch > 0 else { return }
        if let spread = strip.releaseSpread(startOffsetX: dragStartOffset.x,
                                            offsetX: pagerScrollView.contentOffset.x,
                                            velocityX: velocity.x * 1000) ?? landing {
            targetContentOffset.pointee.x = strip.offsetX(of: spread)
        }
        notePerfSwipe(landingAt: targetContentOffset.pointee.x)
        let spread = strip.nearestSpread(atOffsetX: targetContentOffset.pointee.x)
        landing = spread
        report(spread)
    }

    /// The swipe was let go past the last spread, by the same rule. Judged
    /// by the finger: beyond its end the strip moves only part of the way.
    private var isReleasedPastTheEnd: Bool {
        let pan = pagerScrollView.panGestureRecognizer
        return chase == nil && !zoomed && strip.releaseLeavesBook(
            startOffsetX: dragStartOffset.x,
            offsetX: dragStartOffset.x - pan.translation(in: rootView).x,
            velocityX: -pan.velocity(in: rootView).x)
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
        guard scrollView === pagerScrollView, !decelerate else { return }
        userScrollDidSettle()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === pagerScrollView else { return }
        userScrollDidSettle()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard scrollView === pagerScrollView, chase == nil else { return }
        userScrollDidSettle()
    }

    private func reportNearestSpread() {
        guard strip.count > 0 else { return }
        report(strip.nearestSpread(atOffsetX: pagerScrollView.contentOffset.x))
    }

    private func report(_ s: Int) {
        guard s != reportedSpread else { return }
        reportedSpread = s
        session.engineDidChangeSpread(s, userInitiated: true)
        updatePriorities()
        updateAccessibility()
    }

    private func userScrollDidSettle() {
        // Under `isApplyingLayout` the engine itself has stopped the strip,
        // on its way to somewhere else.
        guard strip.count > 0, chase == nil, !isApplyingLayout else { return }
        landing = nil
        let s = strip.nearestSpread(atOffsetX: pagerScrollView.contentOffset.x)
        reportedSpread = s
        session.engineDidSettle(on: s)
        didSettleLocally()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        scrollView === zoomScrollView ? stripContainer : nil
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        guard scrollView === zoomScrollView else { return }
        // Zoom always acts on a settled spread.
        if let target = chase?.target ?? landing { finishChase(at: target) }
        landCurl()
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
        if !zoomed { session.regroupAfterZoom() }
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
        // Under the turning pages the strip is where they lead from the
        // start: what counts is what they have uncovered.
        if let curl, curl.isActive { return curl.shows(s) }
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
    /// Asked as the strip's own pan is about to begin.
    var takesSwipe: ((UIPanGestureRecognizer) -> Bool)?

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard super.gestureRecognizerShouldBegin(gestureRecognizer) else { return false }
        return gestureRecognizer !== panGestureRecognizer || takesSwipe?(panGestureRecognizer) ?? true
    }

    override func accessibilityIncrement() {
        onAccessibilityTurn?(.next)
    }

    override func accessibilityDecrement() {
        onAccessibilityTurn?(.previous)
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard let intent = TapIntent(direction, in: readingDirection) else { return false }
        onAccessibilityTurn?(intent)
        return true
    }
}

extension TapIntent {
    /// The turn a three-finger scroll of VoiceOver asks for.
    init?(_ scroll: UIAccessibilityScrollDirection, in reading: ReadingDirection) {
        let rtl = reading == .rightToLeft
        switch scroll {
        case .next: self = .next
        case .previous: self = .previous
        // Content scrolling left reveals what lies to the left: the next
        // spread in a right-to-left book.
        case .left: self = rtl ? .next : .previous
        case .right: self = rtl ? .previous : .next
        default: return nil
        }
    }
}

/// Breaks the CADisplayLink → target retain cycle.
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var owner: ReaderPagerController?

    init(owner: ReaderPagerController) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.chaseStep(link)
    }
}
