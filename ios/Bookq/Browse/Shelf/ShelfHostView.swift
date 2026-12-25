import BookqCore
import Combine
import Metal
import QuartzCore
import simd
import SwiftUI
import UIKit

/// What a shelf hands to whoever opens a book: the gates (offline,
/// hidden, paired) are asked first, then the book comes out.
struct ShelfStage {
    /// Let through: take the book out and open it (at `page`), or go on
    /// into the next room, then call back once.
    let opening: (_ page: ShelfPage?, _ present: @escaping @MainActor () -> Void) -> Void
    /// Refused: the book stays, and shakes its head.
    let refused: () -> Void
    /// The reader is about to go; `page` is where it was left.
    let returning: (_ page: ShelfPage?) -> Void
}

/// Carries how one came into a room from one level's shelf to the next.
@MainActor
enum ShelfPassage {
    /// What the picture showed at the end of the way into a room, for the
    /// room to go on with.
    struct Handoff {
        /// Whose library this is.
        var scope: String
        var spotlight: ShelfSpotlight
        /// In the new room's units.
        var window: ShelfWindow
        var covers: [String: ShelfTextures.Cover]
        var texts: [ShelfTextures.TextRequest: ShelfTextures.Text]
    }

    private static var entered: (at: CFTimeInterval, from: Handoff)?

    static func enter(_ handoff: Handoff?) { entered = handoff.map { (CACurrentMediaTime(), $0) } }

    /// Nil: just there — the app was opened, or the level shown some other
    /// way.
    static func take() -> Handoff? {
        defer { entered = nil }
        return entered.flatMap { CACurrentMediaTime() - $0.at < 1.5 ? $0.from : nil }
    }
}

/// The walkable shelf: a Metal layer under a transparent scroll view.
///
/// UIKit owns the hand feel — momentum, bouncing, pinching, pull to
/// refresh, the search field's drawer. Each display frame the scroll
/// view's visible rectangle becomes the window `ShelfCamera` looks
/// through, point for point on the plane of the covers, so a tap needs no
/// 3D picking and VoiceOver-style frames are plain rectangles.
///
/// Nothing is drawn while nothing moves: `wake()` starts the display
/// link, and it stops a few seconds after the last reason to draw.
final class ShelfHostView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    struct State {
        var sections: [ShelfSection]
        /// Covers side by side in one bookcase.
        var columns = ShelfMetrics.columns
        /// A new value (the filter text) walks back to the first book.
        var resetToken: String
        /// Room for a button over the floor.
        var bottomReserve: CGFloat
        /// Keeps the place across search (the root level).
        var memoryLevel: String?
        /// Server and account: nothing drawn for one is kept for another.
        var scope: String
        var model: AppModel
        var look: (ShelfItem) -> ShelfLook
        var coverURL: (ShelfItem, Int) -> URL?
        /// What the room behind a folder starts with, and one picture of
        /// all the covers in it.
        var inside: (ShelfItem) -> ShelfInside
        var sheetURL: (ShelfItem, [ShelfItem], Int) -> URL?
        var open: (ShelfItem, ShelfStage) -> Void
        var menu: (ShelfItem) -> UIMenu?
        var onRefresh: () async -> Void
        /// Publishes whenever `look` may answer differently …
        var changes: AnyPublisher<Void, Never>
        /// … and reads what else it depends on (`@Observable` stores).
        var watch: () -> Void
        var isOnline: () -> Bool
    }

    private final class Canvas: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        var metal: CAMetalLayer { layer as! CAMetalLayer }
    }

    /// The display link must not keep the view alive.
    @MainActor private final class LinkTarget: NSObject {
        weak var view: ShelfHostView?
        @objc func tick(_ link: CADisplayLink) {
            guard let view else { return link.invalidate() }
            view.tick(link)
        }
    }

    private enum Motion {
        case none
        /// Taking a book out; `done` fires at the end, once.
        case opening(since: CFTimeInterval, done: @MainActor () -> Void)
        /// Inside it: the reader is up, or the next room is.
        case inside
        case closing(since: CFTimeInterval)
        /// Coming into this room.
        case arriving(since: CFTimeInterval, from: ShelfPassage.Handoff?)
    }

    static let openingTime: CFTimeInterval = 0.62
    /// Into the next room it is a longer way.
    static let enteringTime: CFTimeInterval = 0.80
    /// The bars over a level just entered: its search field shows, which
    /// here may have been scrolled away.
    private static var startInsets: (size: CGSize, insets: UIEdgeInsets)?
    static let closingTime: CFTimeInterval = 0.52
    static let arrivingTime: CFTimeInterval = 0.70

    private let canvas = Canvas()
    let scroll = ShelfScrollView()
    private let content = UIView()
    let walkBar = ShelfWalkBar()

    private let scene: ShelfScene
    private let renderer: ShelfRenderer
    private var state: State?
    /// The part of `state` the furniture was last laid out for.
    private var laidOut: (sections: [ShelfSection], columns: Int, reserve: CGFloat, token: String)?
    private var handoff: ShelfPassage.Handoff?
    private var looksArePending = false
    private var stateChanges: AnyCancellable?
    private var readerChanges: AnyCancellable?
    private var isObserving = false
    private var wasOnline = false

    private var link: CADisplayLink?
    private var awakeUntil: CFTimeInterval = 0
    private var lastTick: CFTimeInterval = 0
    private var drawnWindow: ShelfWindow?

    private var motion = Motion.none
    private var velocity: Float = 0
    private var eyeOffset = SIMD2<Float>(0, 0)
    private var stride: Float = 0
    private var dust: Float = 0
    private let tilt = ShelfTilt()

    /// Points per wall unit at zoom 1; 0 before the first layout.
    private(set) var basePoints: CGFloat = 0
    private var laidOutSize = CGSize.zero
    private var laidOutInsets = UIEdgeInsets.zero
    private var laidOutType: UIContentSizeCategory?
    private var pendingAnchor: BrowseScrollAnchor?
    private var dragStart = CGPoint.zero
    /// Someone has gone somewhere. Until then the start stays the start,
    /// whatever is added there and however the bars settle at launch.
    private var hasWalked = false
    private var lastBay = 0
    private let footstep = UIImpactFeedbackGenerator(style: .soft)
    private let take = UIImpactFeedbackGenerator(style: .medium)

    /// Running average of the GPU's time per frame, for the governor.
    private var gpuMilliseconds = 0.0
    private var slowFrames = 0

    init?(gpu: ShelfGPU) {
        guard let pipelines = gpu.pipelines, let renderer = ShelfRenderer(gpu: gpu) else { return nil }
        self.renderer = renderer
        scene = ShelfScene(textures: ShelfTextures(gpu: pipelines))
        super.init(frame: .zero)
        backgroundColor = UIColor(Theme.canvas)
        clipsToBounds = true

        canvas.isUserInteractionEnabled = false
        canvas.metal.device = pipelines.device
        canvas.metal.pixelFormat = ShelfGPU.screenFormat
        canvas.metal.framebufferOnly = true
        canvas.metal.isOpaque = true
        canvas.metal.backgroundColor = UIColor(Theme.canvas).cgColor
        addSubview(canvas)

        scroll.delegate = self
        scroll.backgroundColor = .clear
        scroll.contentInsetAdjustmentBehavior = .always
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceVertical = true
        scroll.alwaysBounceHorizontal = true
        scroll.isDirectionalLockEnabled = true
        scroll.minimumZoomScale = 0.34
        scroll.maximumZoomScale = 2.6
        scroll.keyboardDismissMode = .onDrag
        scroll.accessibilityIdentifier = "shelf"
        scroll.elements = { [weak self] in self?.makeElements() ?? [] }
        scroll.addSubview(content)
        let refresh = UIRefreshControl()
        refresh.tintColor = UIColor(Theme.accent)
        refresh.addTarget(self, action: #selector(refreshPulled(_:)), for: .valueChanged)
        scroll.refreshControl = refresh
        addSubview(scroll)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        scroll.addGestureRecognizer(tap)
        let touch = UILongPressGestureRecognizer(target: self, action: #selector(touched(_:)))
        touch.minimumPressDuration = 0.05
        touch.allowableMovement = 12
        touch.cancelsTouchesInView = false
        touch.delegate = self
        scroll.addGestureRecognizer(touch)
        scroll.addInteraction(UIContextMenuInteraction(delegate: self))

        walkBar.walk = { [weak self] in self?.walk(toFraction: $0) }
        walkBar.stop = { [weak self] in self?.settle(animated: true) }
        walkBar.step = { [weak self] in self?.stepBays($0) }
        addSubview(walkBar)

        scene.textures.changed = { [weak self] in self?.wake(for: 0.4) }
        renderer.finished = { [weak self] in self?.govern(gpu: $0) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(conditionsChanged),
            name: .NSProcessInfoPowerStateDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(conditionsChanged),
            name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(movedToBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(cameToForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(memoryWarned),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        conditionsChanged()
        handoff = ShelfPassage.take()
        motion = .arriving(since: -1, from: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: - Contents

    func update(_ new: State) {
        let old = state
        state = new
        scene.lookProvider = new.look
        scene.coverURL = new.coverURL
        scene.insideProvider = new.inside
        scene.sheetURL = new.sheetURL
        if old == nil {
            pendingAnchor = new.memoryLevel.flatMap { new.model.browseAnchor(level: $0) }
            if let handoff, handoff.scope == new.scope {
                scene.textures.adopt(covers: handoff.covers, texts: handoff.texts)
                scene.spotlight = handoff.spotlight
                motion = .arriving(since: -1, from: handoff)
            }
            handoff = nil
            stateChanges = new.changes.sink { [weak self] in self?.looksChanged() }
            readerChanges = new.model.readerPresentedChanges.sink { [weak self] shown in
                if !shown { self?.readerClosed() }
            }
        } else if old?.scope != new.scope {
            scene.textures.releaseAll()
            scene.forgetPaint()
            wake()
        }
        observe()
        // Under the reader or another level: once, on the way back.
        if case .inside = motion, window == nil { return }
        applyState()
        looksChanged()
    }

    /// Lays the shelf out again if what stands on it changed.
    private func applyState() {
        guard let state else { return }
        let old = laidOut
        guard old == nil || old!.sections != state.sections || old!.columns != state.columns
            || old!.reserve != state.bottomReserve || old!.token != state.resetToken else { return }
        laidOut = (state.sections, state.columns, state.bottomReserve, state.resetToken)
        relayout(keepPlace: old?.token == state.resetToken)
        if let old, old.token != state.resetToken {
            hasWalked = false
            scroll.setContentOffset(startOffset, animated: false)
        }
        wake()
    }

    /// A store published something. Most of that changes nothing here (the
    /// tree is polled every few seconds), and then nothing is drawn: this
    /// screen must be able to come to rest.
    private func looksChanged() {
        guard !looksArePending else { return }
        looksArePending = true
        // `objectWillChange` comes before the change itself.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            looksArePending = false
            let online = state?.isOnline() ?? false
            let cameBack = online && !wasOnline
            wasOnline = online
            if cameBack { scene.textures.retryFailed() }
            let differs = window != nil && scene.drawnLooksDiffer()
            scene.looksChanged()
            if cameBack || differs { wake(for: 0.5) }
        }
    }

    /// Whether drawing has stopped, and whether something is being opened
    /// or put back (tests).
    var isResting: Bool { link?.isPaused ?? true }
    var isMovingBetweenRooms: Bool { motionIsRunning }

    /// One tracking at a time: it ends with the first change it reports.
    private func observe() {
        guard !isObserving, let watch = state?.watch else { return }
        isObserving = true
        withObservationTracking(watch) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.isObserving = false
                self.looksChanged()
                self.observe()
            }
        }
    }

    func dismantle() {
        link?.invalidate()
        link = nil
        tilt.stop()
        cancelOpening()
        dropCurtain()
        scene.textures.releaseAll()
        if let level = state?.memoryLevel {
            state?.model.saveBrowseAnchor(pendingAnchor ?? captureAnchor(), level: level)
        }
    }

    // MARK: - Layout

    /// The part of the view bars do not cover.
    private var usable: CGRect { bounds.inset(by: safeAreaInsets) }

    /// Points per wall unit: whole bookcases across, and never so large
    /// that fewer than one and a bit rows fit (landscape phones).
    static func basePoints(for size: CGSize, columns: Int = ShelfMetrics.columns) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        let m = ShelfMetrics.self, pitch = m.bayPitch(columns: columns)
        let bays = max(1, ((size.width / 118 - m.postWidth) / pitch).rounded(.down))
        let wide = size.width / (bays * pitch + m.postWidth + 2 * m.sideMargin)
        return min(wide, size.height / (m.rowHeight * 1.22))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = bounds
        let scale = traitCollection.displayScale
        canvas.metal.contentsScale = scale
        let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if canvas.metal.drawableSize != pixels, pixels.width > 0 { canvas.metal.drawableSize = pixels }
        if scroll.frame != bounds { scroll.frame = bounds }
        walkBar.frame = ShelfWalkBar.frame(in: usable)
        let type = traitCollection.preferredContentSizeCategory
        if bounds.size != laidOutSize || safeAreaInsets != laidOutInsets || type != laidOutType {
            let resized = laidOutSize != .zero && bounds.size != laidOutSize
            let anchor = resized ? captureAnchor() : nil
            laidOutSize = bounds.size
            laidOutInsets = safeAreaInsets
            laidOutType = type
            if let anchor, pendingAnchor == nil { pendingAnchor = anchor }
            relayout(keepPlace: true)
            wake()
        }
        // What came while the shelf was covered, now that the bars around
        // it are back in their places.
        if window != nil { applyState() }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func fittingRows(_ base: CGFloat, in area: CGRect) -> Int {
        max(1, Int(area.height / base / ShelfMetrics.rowHeight))
    }

    private func relayout(keepPlace: Bool) {
        guard let state, usable.width > 0, usable.height > 0 else { return }
        let firstTime = basePoints == 0
        basePoints = Self.basePoints(for: usable.size, columns: state.columns)
        let rows = fittingRows(basePoints, in: usable)
        let reference = keepPlace && !firstTime ? placeToKeep() : nil
        let moving: Bool = switch motion {
        case .inside, .closing: false
        default: window != nil
        }
        scene.set(sections: state.sections, columns: state.columns, fittingRows: rows, moving: moving)
        let zoom = scroll.zoomScale
        let size = CGSize(width: scene.layout.width * basePoints, height: scene.layout.height * basePoints)
        content.bounds = CGRect(origin: .zero, size: size)
        content.center = CGPoint(x: size.width * zoom / 2, y: size.height * zoom / 2)
        scroll.contentSize = CGSize(width: size.width * zoom, height: size.height * zoom)
        updateInsets()
        walkBar.configure(count: scene.layout.bays.count) { [weak self] in self?.walkLabel($0) ?? "" }
        if let anchor = pendingAnchor, !scene.layout.slots.isEmpty {
            pendingAnchor = nil
            restore(anchor)
        } else if !hasWalked {
            scroll.contentOffset = startOffset
        } else if let reference, let slot = scene.slot(reference.id) {
            // Something came or went before it: the shelf moves, not you.
            scroll.contentOffset = restOffset(
                near: CGPoint(x: slot.cover.x * points - reference.at.x,
                              y: slot.cover.y * points - reference.at.y),
                from: scroll.contentOffset, direction: 0)
        } else if keepPlace {
            scroll.contentOffset = clamped(scroll.contentOffset)
        }
        aimAtNextRoom()
        noteBay(feel: false)
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    /// Centres what is smaller than the view (stepping far back).
    private func updateInsets() {
        guard scroll.refreshControl?.isRefreshing != true else { return }
        let free = CGSize(width: usable.width - scroll.contentSize.width,
                          height: usable.height - scroll.contentSize.height)
        let side = max(free.width / 2, 0), above = max(free.height * 0.5, 0)
        let inset = UIEdgeInsets(top: above, left: side,
                                 bottom: above + (state?.bottomReserve ?? 0), right: side)
        if scroll.contentInset != inset { scroll.contentInset = inset }
    }

    private var startOffset: CGPoint {
        CGPoint(x: -scroll.adjustedContentInset.left, y: -scroll.adjustedContentInset.top)
    }

    private func clamped(_ p: CGPoint) -> CGPoint {
        let i = scroll.adjustedContentInset
        let maxX = max(scroll.contentSize.width + i.right - bounds.width, -i.left)
        let maxY = max(scroll.contentSize.height + i.bottom - bounds.height, -i.top)
        return CGPoint(x: min(max(p.x, -i.left), maxX), y: min(max(p.y, -i.top), maxY))
    }

    /// Points per wall unit now.
    private var points: CGFloat { basePoints * scroll.zoomScale }

    // MARK: - Place

    private var centreBay: Int {
        guard points > 0 else { return 0 }
        let x = (scroll.contentOffset.x + usable.midX) / points
        return scene.layout.bays(from: x, to: x).first ?? 0
    }

    /// The book in front and where it stands on screen; nil at the very
    /// start.
    private func placeToKeep() -> (id: String, at: CGPoint)? {
        let start = startOffset, now = scroll.contentOffset
        guard hasWalked, points > 0, now.x > start.x + 1 || now.y > start.y + 1 else { return nil }
        let top = (now.y + usable.minY) / points
        let slots = scene.layout.slots[scene.layout.bays[centreBay].slots]
        guard let slot = slots.first(where: { $0.cover.midY > top }) ?? slots.first else { return nil }
        return (slot.id, CGPoint(x: slot.cover.x * points - now.x, y: slot.cover.y * points - now.y))
    }

    /// Same item ids as the grid's ("level|…"), so the place survives a
    /// change of layout too. nil at the start, whichever book is first
    /// there just now: the resume row comes and goes with the account.
    private func captureAnchor() -> BrowseScrollAnchor? {
        guard hasWalked, points > 0, !scene.layout.slots.isEmpty,
              scroll.contentOffset.x > startOffset.x + 1 || scroll.contentOffset.y > startOffset.y + 1
        else { return nil }
        let top = (scroll.contentOffset.y + usable.minY) / points
        let slots = scene.layout.slots[scene.layout.bays[centreBay].slots]
        let shown = slots.filter { $0.cover.midY > top }
        let entries = (shown.isEmpty ? Array(slots) : Array(shown)).prefix(12).map {
            BrowseScrollAnchor.Entry(id: "level|" + $0.id, top: ($0.hit.y - top) * basePoints)
        }
        return entries.isEmpty ? nil : BrowseScrollAnchor(entries: entries)
    }

    private func restore(_ anchor: BrowseScrollAnchor) {
        for entry in anchor.entries where entry.id.hasPrefix("level|") {
            guard let slot = scene.slot(String(entry.id.dropFirst(6))) else { continue }
            let first = scene.layout.slots.first?.id == slot.id
            hasWalked = !first
            scroll.contentOffset = first ? startOffset
                : restOffset(near: offset(showing: slot), from: scroll.contentOffset, direction: 0)
            return
        }
    }

    /// The offset with the slot's bookcase and row at the top left.
    private func offset(showing slot: ShelfSlot) -> CGPoint {
        CGPoint(x: (scene.layout.bays[slot.bay].x - ShelfMetrics.postWidth) * points - usable.minX,
                y: (scene.layout.bays[slot.bay].rows[slot.row].top) * points - usable.minY)
    }

    /// Where a walk comes to rest: whole bookcases, whole rows.
    private func restOffset(near p: CGPoint, from start: CGPoint, direction: Int) -> CGPoint {
        let layout = scene.layout, u = points
        guard u > 0, scroll.zoomScale > 0.72 else { return clamped(p) }
        let wide = usable.width / u, high = (usable.height - (state?.bottomReserve ?? 0)) / u
        let x = ShelfSnap.restX(proposed: (p.x + usable.minX) / u, start: (start.x + usable.minX) / u,
                                direction: direction, visible: wide, layout: layout)
        let bay = layout.bays(from: x + wide / 2, to: x + wide / 2).first ?? 0
        let y = ShelfSnap.restY(proposed: (p.y + usable.minY) / u, visible: high,
                                bay: layout.bays[bay], height: layout.height)
        return clamped(CGPoint(x: x * u - usable.minX, y: y * u - usable.minY))
    }

    private func settle(animated: Bool) {
        scroll.setContentOffset(restOffset(near: scroll.contentOffset, from: scroll.contentOffset,
                                           direction: 0), animated: animated)
        wake()
    }

    private func walk(toFraction f: CGFloat) {
        hasWalked = true
        let i = scroll.adjustedContentInset
        let maxX = max(scroll.contentSize.width + i.right - bounds.width, -i.left)
        scroll.setContentOffset(CGPoint(x: -i.left + (maxX + i.left) * f, y: scroll.contentOffset.y),
                                animated: false)
        wake()
    }

    private func stepBays(_ by: Int) {
        hasWalked = true
        let layout = scene.layout
        let bay = min(max(centreBay + by, 0), layout.bays.count - 1)
        let x = (layout.bays[bay].x - ShelfMetrics.postWidth) * points - usable.minX
        scroll.setContentOffset(
            restOffset(near: CGPoint(x: x, y: scroll.contentOffset.y), from: scroll.contentOffset,
                       direction: 0), animated: true)
        wake()
    }

    private func walkLabel(_ bay: Int) -> String {
        guard scene.layout.bays.indices.contains(bay) else { return "" }
        // The last sign: a bookcase that starts a section inside is
        // better known by what most of it holds.
        return scene.layout.bays[bay].signs.last
            .flatMap { scene.signText($0, bay: bay)?.title } ?? ""
    }

    private func noteBay(feel: Bool) {
        let bay = centreBay
        if bay != lastBay {
            lastBay = bay
            if feel { footstep.impactOccurred(intensity: 0.45) }
        }
        let i = scroll.adjustedContentInset
        let span = scroll.contentSize.width + i.right - bounds.width + i.left
        walkBar.show(bay: bay, fraction: span > 1 ? (scroll.contentOffset.x + i.left) / span : 0)
        walkBar.isHidden = scene.layout.bays.count < 2
    }

    // MARK: - Scroll view

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        noteBay(feel: scrollView.isDragging || scrollView.isDecelerating || walkBar.isTracking)
        wake()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        hasWalked = true
        updateInsets()
        wake()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStart = scrollView.contentOffset
        hasWalked = true
        release()
        footstep.prepare()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard !scrollView.isZooming, scrollView.zoomScale > 0.72 else { return }
        // Pulled past an edge (refresh, bounce): leave that to UIKit.
        var target = targetContentOffset.pointee
        if abs(velocity.x) < 2.2 {
            // An everyday flick goes to the next bookcase; it takes a
            // hard one to run past several.
            let step = max(scene.layout.bayPitch * points, usable.width) * 1.2
            target.x = min(max(target.x, dragStart.x - step), dragStart.x + step)
        }
        let top = -scrollView.adjustedContentInset.top
        let sideways = abs(velocity.x) > abs(velocity.y)
        let direction = sideways && abs(velocity.x) > 0.25 ? (velocity.x > 0 ? 1 : -1) : 0
        var rest = restOffset(near: target, from: dragStart, direction: direction)
        if scrollView.contentOffset.y < top { rest.y = target.y }
        targetContentOffset.pointee = rest
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        // Almost where it was: back to exactly there.
        if abs(scale - 1) < 0.08, scale != 1 { scrollView.setZoomScale(1, animated: true) }
        wake()
    }

    @objc private func refreshPulled(_ control: UIRefreshControl) {
        guard let state else { return control.endRefreshing() }
        scene.textures.retryFailed()
        Task { @MainActor in
            await state.onRefresh()
            control.endRefreshing()
            self.wake()
            // Left alone while it was turning.
            try? await Task.sleep(for: .seconds(0.5))
            self.updateInsets()
        }
    }

    // MARK: - Touch

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    private func slot(at point: CGPoint) -> ShelfSlot? {
        // `point` is in the scroll view's coordinates: already offset.
        guard points > 0 else { return nil }
        return scene.layout.slot(atX: point.x / points, y: point.y / points)
    }

    private var isIdle: Bool {
        switch motion {
        case .none, .closing, .arriving: true
        case .opening, .inside: false
        }
    }

    /// A finger resting on a book draws it out a little.
    @objc private func touched(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard isIdle, !scroll.isDragging, !scroll.isDecelerating,
                  let slot = slot(at: gesture.location(in: scroll)) else { return }
            scene.pressed = slot.id
            take.prepare()
        case .ended, .cancelled, .failed:
            release()
        default:
            break
        }
        wake()
    }

    private func release() {
        guard scene.pressed != nil else { return }
        scene.pressed = nil
        wake()
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: scroll)
        guard isIdle, points > 0 else { return }
        if scroll.zoomScale < 0.6 {
            // Too far away to read a title: walk up to that bookcase.
            let p = CGPoint(x: point.x / points, y: point.y / points)
            let layout = scene.layout
            guard let b = layout.bay(atX: p.x) else { return }
            let size = CGSize(width: usable.width / basePoints, height: usable.height / basePoints)
            let y = min(max(p.y - size.height / 2, 0), max(layout.height - size.height, 0))
            let rest = ShelfSnap.restY(proposed: y, visible: size.height, bay: layout.bays[b],
                                       height: layout.height)
            scroll.zoom(to: CGRect(x: (layout.bays[b].x - ShelfMetrics.postWidth) * basePoints,
                                   y: rest * basePoints, width: usable.width, height: usable.height),
                        animated: true)
            wake()
            return
        }
        guard let slot = slot(at: point) else { return }
        open(slot.id)
    }

    /// A tap, VoiceOver's or Switch Control's activation.
    @discardableResult
    func open(_ id: String) -> Bool {
        guard isIdle, let state, let item = scene.item(id) else { return false }
        state.open(item, makeStage(id, leadsToRoom: item.kind == .series || item.kind == .shelf))
        return true
    }

    private func makeStage(_ id: String, leadsToRoom: Bool) -> ShelfStage {
        ShelfStage(
            opening: { [weak self] page, present in
                guard let self else { return present() }
                let way: ShelfOpening.Way = !leadsToRoom ? .reader
                    : self.scene.item(id)?.kind == .shelf ? .shelf : .volumes
                self.takeOut(id, way: way, page: page, then: present)
            },
            refused: { [weak self] in
                self?.scene.shake(id, at: CACurrentMediaTime())
                self?.wake(for: 1)
            },
            returning: { [weak self] page in self?.drawCurtain(page) })
    }

    /// For what opens a book from outside the shelf (the menu, the series
    /// button): nil unless the book is in sight and at rest.
    func stage(of id: String, leadsToRoom: Bool) -> ShelfStage? {
        guard window != nil, isIdle, points > 0, let rect = scene.coverRect(id) else { return nil }
        let frame = onScreen(rect)
        guard usable.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
        return makeStage(id, leadsToRoom: leadsToRoom)
    }

    // MARK: - Opening and coming back

    private func takeOut(_ id: String, way: ShelfOpening.Way, page: ShelfPage?,
                         then done: @escaping @MainActor () -> Void) {
        // No screen to play it on: straight in.
        guard window != nil, scene.slot(id) != nil, basePoints > 0, isIdle else { return done() }
        finishClosing()
        scene.spotlight = .none
        hangShield()
        take.impactOccurred(intensity: 0.7)
        scroll.setContentOffset(scroll.contentOffset, animated: false)   // stop walking
        scroll.isUserInteractionEnabled = false
        scene.pressed = nil
        scene.opening = ShelfOpening(id: id, way: way, page: page, t: 0)
        aimAtNextRoom()
        if way == .reader, let window {
            hangCurtain(in: window, page: page)
            // The reader's own request, a moment early.
            if let page {
                let target = ReaderSession.decodeTarget(viewport: window.bounds.size,
                                                        scale: traitCollection.displayScale)
                if let target {
                    firstPage = Task {
                        _ = try? await ImagePipeline.shared.image(
                            ImageRequest(url: page.full, target: target))
                    }
                }
            }
        }
        let began = CACurrentMediaTime()
        motion = .opening(since: began, done: done)
        wake()
        // The display link may be stopped under us (a call, a scene going
        // inactive); what the tap asked for still happens.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.enteringTime + 0.4))
            if let self, case .opening(let since, _) = self.motion, since == began {
                self.finishOpening()
            }
        }
    }

    /// The view went away in the middle of it (another tab, Back, signed
    /// out): whatever was asked for is off.
    private func cancelOpening() {
        guard case .opening = motion else { return }
        motion = .none
        scene.opening = nil
        scroll.isUserInteractionEnabled = true
        dropCurtain()
        dropShield()
    }

    /// While a book opens, the bars around the shelf must not lead
    /// anywhere else: two places would be entered at once.
    private var shield: UIView?

    private func hangShield() {
        guard let window else { return }
        let new = UIView(frame: window.bounds)
        new.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(new)
        shield = new
    }

    private func dropShield() {
        shield?.removeFromSuperview()
        shield = nil
    }

    private func finishOpening() {
        guard case .opening(_, let done) = motion else { return }
        scene.opening?.t = 1
        motion = .inside
        dropShield()
        curtain?.show(1, paper: .zero)
        if let opening = scene.opening, opening.way != .reader, let roomInside {
            let (covers, texts) = scene.handoff(opening.id)
            ShelfPassage.enter(.init(scope: state?.scope ?? "", spotlight: opening.way == .shelf ? .bookcase : .books,
                                     window: ShelfWindow(roomInside), covers: covers, texts: texts))
            holdPicture()
        }
        done()
        if let curtain {
            // The reader comes up in the next turns of the run loop.
            Task {
                try? await Task.sleep(for: .seconds(0.12))
                curtain.lift()
            }
        }
        curtain = nil
        // Nothing came up after all (signed out meanwhile, a hidden
        // folder): do not stay in the dark.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.9))
            guard let self, case .inside = self.motion, self.window != nil,
                  self.state?.model.isReaderPresented != true else { return }
            self.comeBack()
        }
    }

    /// What the next room shows first, in its own units.
    private var roomInside: ShelfRect?

    private func aimAtNextRoom() {
        guard let way = scene.opening?.way, way != .reader else { return }
        roomInside = arrivalWindow()
        if let roomInside {
            scene.opening?.room = ShelfSpace(showing: ShelfWindow(roomInside), in: scrollWindow)
        }
    }

    /// The whole view, bars included, in front of the start of the level
    /// being entered.
    private func arrivalWindow() -> ShelfRect? {
        guard basePoints > 0, let id = scene.opening?.id, let count = scene.insideCount(id) else { return nil }
        let insets = Self.startInsets.flatMap { $0.size == bounds.size ? $0.insets : nil } ?? safeAreaInsets
        let usable = bounds.inset(by: insets)
        let u = Self.basePoints(for: usable.size, columns: ShelfMetrics.columns(for: count))
        let r = ShelfMiniature.arrival(count: count, width: usable.width / u, height: usable.height / u,
                                       fittingRows: fittingRows(u, in: usable))
        return ShelfRect(x: r.x - usable.minX / u, y: r.y - usable.minY / u,
                         width: bounds.width / u, height: bounds.height / u)
    }

    /// The next level's view needs a frame or two before it can draw; the
    /// last picture of this one stays up meanwhile and then melts into it.
    private func holdPicture() {
        guard let window, let picture = window.snapshotView(afterScreenUpdates: false) else { return }
        picture.isUserInteractionEnabled = false
        window.addSubview(picture)
        UIView.animate(withDuration: 0.20, delay: 0.07, options: .curveEaseInOut) {
            picture.alpha = 0
        } completion: { _ in
            picture.removeFromSuperview()
        }
    }

    private weak var lastWindow: UIWindow?
    private var curtain: ShelfCurtain?
    private var firstPage: Task<Void, Never>?

    private func hangCurtain(in window: UIWindow, page: ShelfPage?) {
        curtain?.removeFromSuperview()
        let new = ShelfCurtain(page: page, background: ReaderPreferences.shared.background.uiColor)
        window.addSubview(new)
        curtain = new
        lastWindow = window
    }

    /// Called just before the reader goes: covers the swap with the page
    /// it shows. The book put back is the one that was read last, should
    /// the reader have gone on to another volume standing here.
    private func drawCurtain(_ page: ShelfPage?) {
        guard case .inside = motion, let window = lastWindow else { return }
        if let page, let opened = scene.opening?.id, opened.hasPrefix("folder|") {
            let id = ShelfItem(kind: .work, path: page.path, title: "").id
            if id != opened, let slot = scene.slot(id) {
                scene.opening?.id = id
                if !usable.intersects(onScreen(slot.cover)) {
                    scroll.contentOffset = restOffset(near: offset(showing: slot),
                                                      from: scroll.contentOffset, direction: 0)
                }
            }
        }
        scene.opening?.page = page
        hangCurtain(in: window, page: page)
        curtain?.show(1, paper: .zero)
    }

    private func dropCurtain() {
        curtain?.removeFromSuperview()
        curtain = nil
    }

    private func readerClosed() {
        // Not on screen: a room further back on the stack, which comes back
        // when someone walks into it — or the reader closed over another
        // tab, and the curtain has nothing to open on.
        guard window == nil else { return comeBack() }
        guard curtain != nil else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.4))
            if let self, self.window == nil { self.dropCurtain() }
        }
    }

    /// The reader closed, or the user walked back into this room.
    private func comeBack() {
        guard case .inside = motion else { return }
        ShelfPassage.enter(.none)   // lets go of what a room did not take
        motion = .closing(since: CACurrentMediaTime())
        scroll.isUserInteractionEnabled = true
        wake()
    }

    private func finishClosing() {
        guard case .closing = motion else { return }
        dropCurtain()
        scene.opening = nil
        motion = .none
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            linkToNavigationItem()
            startLink()
            setNeedsLayout()
            looksChanged()
            if state?.model.isReaderPresented != true { comeBack() }
            wake()
        } else {
            // Covered by the reader or the next level.
            cancelOpening()
            // A swipe back that was let go again: still in there.
            if case .closing = motion {
                motion = .inside
                scene.opening?.t = 1
                dropCurtain()
            }
            link?.invalidate()
            link = nil
            tilt.stop()
            // Several rooms may lie behind each other on the stack.
            if state?.model.isReaderPresented != true { scene.textures.trim(to: 24 << 20) }
        }
    }

    /// See `BrowseCollectionView.linkToNavigationItem`: the level's search
    /// drawer and the bars follow this scroll view.
    private func linkToNavigationItem() {
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController, vc.parent is UINavigationController {
                vc.setContentScrollView(scroll)
                return
            }
            responder = current.next
        }
    }

    // MARK: - Frames

    private func startLink() {
        guard link == nil else { return }
        let target = LinkTarget()
        target.view = self
        let link = CADisplayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Something changed: draw at full rate for a moment, then let the
    /// dust settle.
    func wake(for seconds: CFTimeInterval = 1) {
        awakeUntil = max(awakeUntil, CACurrentMediaTime() + seconds)
        guard let link, link.isPaused else { return }
        lastTick = 0
        link.isPaused = false
    }

    /// Seconds the light plays on after the last movement.
    static var lingering: CFTimeInterval = 7

    private func tick(_ link: CADisplayLink) {
        guard state != nil, basePoints > 0, window != nil else { return }
        let now = link.targetTimestamp
        let dt = Float(lastTick > 0 ? min(max(now - lastTick, 1 / 240), 0.1) : 1 / 60)
        lastTick = now
        if case .arriving(let since, let handoff) = motion, since < 0 {
            // The first frame there is something to see.
            motion = .arriving(since: now, from: handoff)
            canvas.metal.backgroundColor = UIColor(Theme.canvas).cgColor
            scene.lightUp(at: now, from: scene.layout.bays[centreBay].midX, handedOver: handoff != nil)
        }
        let camera = camera(now: now, dt: dt)
        let wantsMore = scene.isAnimating || abs(velocity) > 0.02 || motionIsRunning
            || scroll.isDragging || scroll.isDecelerating || scroll.isZooming || walkBar.isTracking
        if wantsMore { awakeUntil = max(awakeUntil, now + 0.3) }
        let active = now < awakeUntil
        let fading = !active && now < awakeUntil + Self.lingering
        dust = ShelfMath.ease(dust, to: active || now < awakeUntil + Self.lingering - 2 ? 1 : 0,
                              rate: 1.2, dt: dt)
        let scale = traitCollection.displayScale
        scene.build(ShelfScene.View(
            window: camera.window, basePixels: basePoints * scale, pixels: points * scale,
            titlePixels: titlePoints(basePoints) * scale, now: now, dt: dt,
            drawn: bounds.width * scale / CGFloat(max(camera.window.width, 0.01)),
            rooms: (1...ShelfMetrics.columns).map {
                let u = Self.basePoints(for: usable.size, columns: $0)
                return (u * scale, titlePoints(u) * scale)
            }))
        renderer.draw(scene.frame, camera: camera, time: now, floorY: -Float(scene.floorY),
                      crownY: -Float(ShelfMetrics.topMargin - 0.11), to: canvas.metal)
        moveCurtain(camera)
        advanceMotion(now)
        walkBar.setAwake(active)
        setRate(link, active: active)
        if !active && !fading && !scene.textures.isLoading {
            link.isPaused = true
            tilt.stop()
            velocity = 0
        }
    }

    private func moveCurtain(_ camera: ShelfCamera) {
        guard let curtain, let opening = scene.opening, let space = curtain.superview,
              let (a, b) = scene.paper(opening.id) else { return }
        let m = ShelfMath.window(rect: camera.window, eye: camera.eye)
        func point(_ p: SIMD3<Float>) -> CGPoint {
            let q = m * SIMD4(p, 1)
            return CGPoint(x: CGFloat(q.x / q.w + 1) / 2 * bounds.width,
                           y: CGFloat(1 - q.y / q.w) / 2 * bounds.height)
        }
        let p = convert(point(a), to: space), q = convert(point(b), to: space)
        curtain.show(opening.t, paper: CGRect(x: p.x, y: p.y, width: q.x - p.x, height: q.y - p.y))
    }

    private func setRate(_ link: CADisplayLink, active: Bool) {
        let screen = Float(window?.screen.maximumFramesPerSecond ?? 60)
        let top = ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : screen
        let range = active
            ? CAFrameRateRange(minimum: min(60, top), maximum: top, preferred: top)
            : CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
        if link.preferredFrameRateRange != range { link.preferredFrameRateRange = range }
    }

    /// Title size at zoom 1: the size the grid uses, unless two lines of
    /// it would not fit the board's edge.
    private func titlePoints(_ base: CGFloat) -> CGFloat {
        let fit = (ShelfMetrics.lipHeight - 0.07) / 2.42 * base
        let wanted = UIFont.preferredFont(
            forTextStyle: .subheadline, compatibleWith: traitCollection).pointSize
        return min(wanted, fit)
    }

    private var motionIsRunning: Bool {
        switch motion {
        case .none, .inside: false
        case .opening, .closing, .arriving: true
        }
    }

    private func progress(_ since: CFTimeInterval, _ now: CFTimeInterval, _ length: CFTimeInterval) -> Float {
        Float(min(max((now - since) / length, 0), 1))
    }

    private var openingLength: CFTimeInterval {
        scene.opening?.way == .reader ? Self.openingTime : Self.enteringTime
    }

    private func advanceMotion(_ now: CFTimeInterval) {
        switch motion {
        case .opening(let since, _):
            if now - since >= openingLength { finishOpening() }
        case .closing(let since):
            if now - since >= Self.closingTime { finishClosing() }
        case .arriving(let since, _):
            if now - since >= Self.arrivingTime {
                motion = .none
                scene.spotlight = .none
                if !hasWalked { Self.startInsets = (bounds.size, safeAreaInsets) }
            }
        case .none, .inside:
            break
        }
    }

    /// The scroll view's visible rectangle on the plane of the covers.
    private var scrollWindow: ShelfWindow {
        let u = points, o = scroll.contentOffset
        return ShelfWindow(minX: Float(o.x / u), maxX: Float((o.x + bounds.width) / u),
                           minY: -Float((o.y + bounds.height) / u), maxY: -Float(o.y / u))
    }

    private func camera(now: CFTimeInterval, dt: Float) -> ShelfCamera {
        var window = scrollWindow
        // Walking: the head runs a little ahead of the feet and bobs.
        let moved = drawnWindow.map { (window.midX - $0.midX) / dt } ?? 0
        drawnWindow = window
        velocity = ShelfMath.ease(velocity, to: min(max(moved, -40), 40), rate: 10, dt: dt)
        let speed = abs(velocity)
        stride += speed * dt * 1.9
        let near = min(window.height / 9, 1.4)
        let lookAhead = velocity / (1 + speed * 0.09) * 0.17
        let lean = tilt.offset(in: self.window?.windowScene, dt: dt)
        eyeOffset.x = ShelfMath.ease(eyeOffset.x, to: lookAhead * near + lean.x * 1.5 * near,
                                     rate: 9, dt: dt)
        eyeOffset.y = ShelfMath.ease(eyeOffset.y, to: lean.y * 0.9 * near, rate: 9, dt: dt)
        let bob = abs(sin(stride)) * min(speed / 5, 1) * 0.10 * near

        var fade = SIMD4<Float>(0, 0, 0, 0)
        var dim: Float = 0
        var straight: Float = 0
        if let opening = scene.opening {
            var t: Float
            switch motion {
            case .opening(let since, _): t = progress(since, now, openingLength)
            case .closing(let since): t = 1 - progress(since, now, Self.closingTime)
            default: t = 1
            }
            t = min(max(t, 0), 1)
            scene.opening?.t = t
            if opening.way == .shelf, let mini = scene.miniature(opening.id), let roomInside {
                // Walk up to the small bookcase until it is the real one.
                let front = ShelfWindow(mini.outer(roomInside))
                window = window.approaching(front, ShelfMath.phase(t, 0.02, 1))
            } else if opening.way == .reader, let slot = scene.slot(opening.id) {
                window = window.mixed(with: focus(on: slot, aspect: window.width / window.height),
                                      ShelfMath.phase(t, 0.06, 1))
            }
            dim = ShelfMath.phase(t, 0.08, 0.55)
            straight = ShelfMath.phase(t, 0.1, 0.8)
            switch opening.way {
            case .reader: break   // the curtain does the rest, over the bars as well
            case .shelf: dim = ShelfMath.phase(t, 0.35, 1)
            case .volumes: dim = ShelfMath.phase(t, 0.15, 0.85)
            }
        }
        if case .arriving(let since, let handoff) = motion {
            let t = since < 0 ? 0 : progress(since, now, Self.arrivingTime)
            let rest = 1 - pow(1 - t, 3)
            if let handoff {
                // Goes on where the way in ended; the room around comes
                // out of the dark.
                window = handoff.window.mixed(with: window, ShelfMath.phase(t, 0.15, 0.9))
                straight = 1 - ShelfMath.phase(t, 0.15, 1)
                dim = 1 - ShelfMath.phase(t, 0.12, 0.95)
            } else {
                // The first room of all is just there, and lights up.
                window = window.scaled(ShelfMath.mix(1.06, 1, rest), x: window.midX, y: window.midY)
                fade = SIMD4(SIMD3(0.004, 0.004, 0.005), 1 - ShelfMath.phase(t, 0, 0.5))
            }
        }
        let eye = ShelfCamera.eye(
            over: window, offset: SIMD2(eyeOffset.x, eyeOffset.y + bob) * (1 - straight),
            floorY: -Float(scene.floorY))
        return ShelfCamera(window: window, eye: eye, dim: dim, fade: fade, dust: dust)
    }

    /// The window that ends up inside the opened book.
    private func focus(on slot: ShelfSlot, aspect: Float) -> ShelfWindow {
        let height = max(1.5, 1 / aspect) * 0.92, width = height * aspect
        let x = Float(slot.cover.midX), y = -Float(slot.cover.midY)
        return ShelfWindow(minX: x - width / 2, maxX: x + width / 2,
                           minY: y - height / 2, maxY: y + height / 2)
    }

    // MARK: - Power

    @objc private func movedToBackground() {
        link?.isPaused = true
        ShelfGPU.shared.releaseTargets()
    }

    @objc private func cameToForeground() { wake() }

    @objc private func memoryWarned() {
        scene.textures.trim(to: 0)
        scene.textures.dropTexts()
        scene.forgetPaint()
        if window == nil { ShelfGPU.shared.releaseTargets() }
    }

    @objc private func conditionsChanged() {
        let info = ProcessInfo.processInfo
        let hot = info.thermalState == .serious || info.thermalState == .critical
        let easy = info.isLowPowerModeEnabled || hot
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderer.quality.bloom = !easy
            self.renderer.quality.dust = !easy
            self.wake()
        }
    }

    /// Steps the effects down on a device whose GPU cannot keep up with
    /// its own display.
    private func govern(gpu ms: Double) {
        #if !targetEnvironment(simulator)
        guard ms > 0, ms < 200 else { return }
        gpuMilliseconds += (ms - gpuMilliseconds) * 0.08
        let budget = 1000 / Double(window?.screen.maximumFramesPerSecond ?? 60) * 0.82
        slowFrames = gpuMilliseconds > budget ? slowFrames + 1 : 0
        guard slowFrames > 45 else { return }
        slowFrames = 0
        if renderer.quality.softShadows {
            renderer.quality.softShadows = false
        } else if renderer.quality.scale > 0.6 {
            renderer.quality.scale -= 0.15
        }
        #endif
    }

    // MARK: - Accessibility

    /// Kept while they are in sight: the accessibility runtime holds on to
    /// the element objects without retaining them.
    private var elements: [String: ShelfElement] = [:]

    private func onScreen(_ r: ShelfRect) -> CGRect {
        CGRect(x: r.x * points - scroll.contentOffset.x, y: r.y * points - scroll.contentOffset.y,
               width: r.width * points, height: r.height * points)
    }

    /// The books on screen as buttons, in reading order, and the signs.
    /// VoiceOver itself gets the grid (`FolderLevelView`); Voice Control,
    /// Switch Control and the UI tests use these.
    private func makeElements() -> [Any] {
        guard points > 0, let state else { return [] }
        let area = usable
        let shown = scrollWindow
        var out: [ShelfElement] = []
        var kept: [String: ShelfElement] = [:]
        let layout = scene.layout
        func element(_ key: String, _ rect: ShelfRect) -> ShelfElement? {
            guard onScreen(rect).intersects(area) else { return nil }
            let e = elements[key] ?? ShelfElement(accessibilityContainer: scroll)
            e.screenRect = { [weak self] in
                guard let self else { return .zero }
                return UIAccessibility.convertToScreenCoordinates(self.onScreen(rect), in: self)
            }
            kept[key] = e
            out.append(e)
            return e
        }
        for b in layout.bays(from: CGFloat(shown.minX) + 0.2, to: CGFloat(shown.maxX) - 0.2) {
            for board in layout.bays[b].signs {
                guard let text = scene.signText(board, bay: b) else { continue }
                let e = element("sign|\(b)|\(board.section)", ShelfRect(
                    x: layout.bays[b].x, y: board.y,
                    width: layout.bays[b].innerWidth, height: ShelfMetrics.signHeight))
                e?.accessibilityLabel = [text.title, text.detail].compactMap { $0 }
                    .joined(separator: " ")
                e?.accessibilityTraits = .header
            }
            for slot in layout.slots[layout.bays[b].slots] {
                guard let item = scene.item(slot.id), let e = element(slot.id, slot.hit)
                else { continue }
                let look = state.look(item)
                e.accessibilityIdentifier = item.accessibilityID
                e.accessibilityLabel = item.spokenLabel ?? item.title
                e.accessibilityValue = item.spokenValue ?? (look.progress > 0
                    ? "\(Int((min(look.progress, 1) * 100).rounded()))% 読了" : "")
                e.accessibilityHint = look.unavailable ? "ダウンロードしていないため、オフラインでは読めません" : ""
                e.accessibilityTraits = .button
                e.activate = { [weak self] in self?.open(slot.id) ?? false }
            }
        }
        elements = kept
        return out
    }
}

// MARK: - Long press

extension ShelfHostView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard isIdle, let slot = slot(at: location), let item = scene.item(slot.id),
              state?.menu(item) != nil else { return nil }
        return UIContextMenuConfiguration(identifier: slot.id as NSString, previewProvider: nil) {
            [weak self] _ in self?.state?.menu(item)
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        preview(identifier)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        preview(identifier)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                willEndFor configuration: UIContextMenuConfiguration,
                                animator: (any UIContextMenuInteractionAnimating)?) {
        release()
    }

    /// The cover itself, lifted out of the picture.
    private func preview(_ identifier: any NSCopying) -> UITargetedPreview? {
        guard let id = identifier as? String, let rect = scene.coverRect(id), let item = scene.item(id),
              points > 0 else { return nil }
        let frame = CGRect(x: rect.x * points, y: rect.y * points,
                           width: rect.width * points, height: rect.height * points)
        let picture = UIImageView(frame: CGRect(origin: .zero, size: frame.size))
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.backgroundColor = UIColor(Theme.placeholder)
        if let sheet = scene.sheetPreview(id) {
            // A small bookcase: its books on dark wood.
            picture.backgroundColor = UIColor(red: 0.20, green: 0.13, blue: 0.09, alpha: 1)
            let image = ThumbWidth.buckets.reversed().lazy
                .compactMap { sheet.url($0).flatMap { ImagePipeline.shared.cachedAnySize(for: $0)?.image } }
                .first
            for (r, cell) in sheet.cells {
                let book = CALayer()
                book.frame = CGRect(x: r.x * frame.width, y: r.y * frame.height,
                                    width: r.width * frame.width, height: r.height * frame.height)
                book.contents = image?.cgImage
                book.contentsRect = CGRect(x: Double(cell % 3) / 3, y: Double(cell / 3) / 3,
                                           width: 1 / 3, height: 1 / 3)
                picture.layer.addSublayer(book)
            }
        } else {
            picture.image = ThumbWidth.buckets.reversed().lazy
                .compactMap { self.state?.coverURL(item, $0) }
                .compactMap { ImagePipeline.shared.cachedAnySize(for: $0)?.image }.first
        }
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: picture.bounds, cornerRadius: 3)
        return UITargetedPreview(view: picture, parameters: parameters,
                                 target: UIPreviewTarget(container: scroll,
                                                         center: CGPoint(x: frame.midX, y: frame.midY)))
    }
}

// MARK: - Parts

/// Its accessibility children are the books, made when asked for.
final class ShelfScrollView: UIScrollView {
    var elements: () -> [Any] = { [] }

    override var isAccessibilityElement: Bool {
        get { false }
        set {}
    }

    override var accessibilityElements: [Any]? {
        get { elements() }
        set {}
    }
}

private final class ShelfElement: UIAccessibilityElement {
    var screenRect: () -> CGRect = { .zero }
    var activate: () -> Bool = { false }

    override var accessibilityFrame: CGRect {
        get { screenRect() }
        set {}
    }

    override func accessibilityActivate() -> Bool { activate() }
}
