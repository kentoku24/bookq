import BookqCore
import SwiftUI
import UIKit

/// Imperative bridge for SwiftUI chrome (tap zones are inside the native
/// pager; sliders/keys/overview call through this controller).
@MainActor
final class ReaderPagerController {
    weak var view: ReaderPagerUIView?

    var isAttached: Bool { view != nil }

    func snapTo(pageIdx: Int, animated: Bool) {
        view?.snapTo(pageIdx: pageIdx, animated: animated)
    }
}

/// SwiftUI wrapper around the native pager. SwiftUI only updates when a
/// page lands (for the counter/slider/progress) or an image reports its
/// aspect ratio — never per animation frame. The 120 Hz strip slide,
/// drag tracking, rubber band, zoom and neighbor previews all live in
/// UIKit / Core Animation, so chrome re-renders cannot hitch a page turn.
struct ReaderPagerView: UIViewRepresentable {
    var work: ReaderWork
    var currentIdx: Int
    var pageAR: [Int: CGFloat]
    var lastAR: CGFloat
    var landscapeSpread: Bool
    var spreadOffset: Int
    var tapForwardLeft: Bool
    var controller: ReaderPagerController
    var urlFor: (PageRef, Bool) -> URL?
    var onLanding: (Int) -> Void
    var onToggleChrome: () -> Void
    var onImageAspect: (Int, CGFloat) -> Void
    var onPinchOut: () -> Void

    final class Coordinator {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ReaderPagerUIView {
        let view = ReaderPagerUIView()
        view.controller = controller
        controller.view = view
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: ReaderPagerUIView, context: Context) {
        if controller.view !== uiView {
            controller.view = uiView
            uiView.controller = controller
        }
        apply(to: uiView)
    }

    static func dismantleUIView(_ uiView: ReaderPagerUIView,
                                coordinator: Coordinator) {
        uiView.shutdown()
    }

    private func apply(to view: ReaderPagerUIView) {
        view.update(
            work: work,
            currentIdx: currentIdx,
            pageAR: pageAR,
            lastAR: lastAR,
            landscapeSpread: landscapeSpread,
            spreadOffset: spreadOffset,
            tapForwardLeft: tapForwardLeft,
            urlFor: urlFor,
            onLanding: onLanding,
            onToggleChrome: onToggleChrome,
            onImageAspect: onImageAspect,
            onPinchOut: onPinchOut)
    }
}

enum PageTier: Equatable {
    case fast, full
}

// MARK: - Native pager

@MainActor
final class ReaderPagerUIView: UIView, UIGestureRecognizerDelegate {
    weak var controller: ReaderPagerController?

    private var work: ReaderWork?
    private var pageAR: [Int: CGFloat] = [:]
    private var localAR: [Int: CGFloat] = [:]
    private var lastAR: CGFloat = 0.7
    private var landscapeSpread = true
    private var spreadOffset = 0
    private var tapForwardLeft = true

    private var urlFor: ((PageRef, Bool) -> URL?)?
    private var onLanding: ((Int) -> Void)?
    private var onToggleChrome: (() -> Void)?
    private var onImageAspect: ((Int, CGFloat) -> Void)?
    private var onPinchOut: (() -> Void)?

    private var pos: CGFloat = 0
    private var posTarget: Int = 0
    private var targetIdx: Int = 0
    private var posAnimating = false
    private var settled = true
    private var chaseLink: CADisplayLink?
    private var chaseLastTime: CFTimeInterval = 0
    private var viewportSize: CGSize = .zero

    private var activeCells: [Int: SpreadCellView] = [:]
    private var cellPool: [SpreadCellView] = []
    private var cellTier: [Int: PageTier] = [:]

    private let prevPreview = PagePreviewView()
    private let nextPreview = PagePreviewView()
    private var prevPreviewSpread: Int?
    private var nextPreviewSpread: Int?
    private var prevPreviewFrame: CGRect?
    private var nextPreviewFrame: CGRect?

    private let panRecognizer = UIPanGestureRecognizer()
    private let tapRecognizer = UITapGestureRecognizer()
    private var dragBase: CGFloat?
    private var dragTransBase: CGFloat = 0
    private var pinchActive = false
    private let turnFeedback = UISelectionFeedbackGenerator()

    private var displayScale: CGFloat {
        let s = window?.screen.scale ?? traitCollection.displayScale
        return s > 0 ? s : 2
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isOpaque = true
        isMultipleTouchEnabled = true
        addSubview(prevPreview)
        addSubview(nextPreview)
        prevPreview.isHidden = true
        nextPreview.isHidden = true

        tapRecognizer.addTarget(self, action: #selector(handleTap(_:)))
        tapRecognizer.numberOfTapsRequired = 1
        tapRecognizer.delegate = self
        tapRecognizer.cancelsTouchesInView = false
        addGestureRecognizer(tapRecognizer)

        panRecognizer.addTarget(self, action: #selector(handlePan(_:)))
        panRecognizer.maximumNumberOfTouches = 1
        panRecognizer.delegate = self
        panRecognizer.cancelsTouchesInView = false
        addGestureRecognizer(panRecognizer)
        tapRecognizer.require(toFail: panRecognizer)
    }

    required init?(coder: NSCoder) { fatalError() }

    func shutdown() {
        stopChase()
        for cell in activeCells.values {
            cell.resetForReuse()
            cell.removeFromSuperview()
        }
        activeCells.removeAll()
        cellPool.removeAll()
        prevPreview.reset()
        nextPreview.reset()
        if controller?.view === self { controller?.view = nil }
        onLanding = nil
        onToggleChrome = nil
        onImageAspect = nil
        onPinchOut = nil
        urlFor = nil
    }

    // MARK: - Update from SwiftUI

    func update(work newWork: ReaderWork,
                currentIdx: Int,
                pageAR newPageAR: [Int: CGFloat],
                lastAR newLastAR: CGFloat,
                landscapeSpread: Bool,
                spreadOffset: Int,
                tapForwardLeft: Bool,
                urlFor: ((PageRef, Bool) -> URL?)?,
                onLanding: ((Int) -> Void)?,
                onToggleChrome: (() -> Void)?,
                onImageAspect: ((Int, CGFloat) -> Void)?,
                onPinchOut: (() -> Void)?) {
        self.urlFor = urlFor
        self.onLanding = onLanding
        self.onToggleChrome = onToggleChrome
        self.onImageAspect = onImageAspect
        self.onPinchOut = onPinchOut
        self.landscapeSpread = landscapeSpread
        self.spreadOffset = spreadOffset
        self.tapForwardLeft = tapForwardLeft
        self.pageAR = newPageAR
        if newLastAR > 0 { self.lastAR = newLastAR }

        let workChanged = self.work != newWork
        if workChanged {
            self.work = newWork
            self.localAR.removeAll()
            stopChase()
            dragBase = nil
            pinchActive = false
            let idx = min(max(currentIdx, 0), max(newWork.images.count - 1, 0))
            targetIdx = idx
            let s = newWork.spreads.isEmpty ? 0
                : min(max(newWork.spreadOf(idx), 0), newWork.spreads.count - 1)
            pos = CGFloat(s)
            posTarget = s
            posAnimating = false
            settled = true
            recycleAllCells()
            prefetch(around: idx, in: newWork)
            if bounds.width > 0, bounds.height > 0 {
                syncCells(forceTierRefresh: true)
                layoutAllActiveCells()
                updateNeighborPreviews()
                renderPosition()
            }
            updateGestureAvailability()
        } else {
            if bounds.width > 0, bounds.height > 0, !activeCells.isEmpty {
                layoutAllActiveCells()
                updateNeighborPreviews()
                renderPosition()
            }
            updateGestureAvailability()
        }
    }

    private func recycleAllCells() {
        for (_, cell) in activeCells {
            cell.resetForReuse()
            cell.removeFromSuperview()
            if cellPool.count < 8 { cellPool.append(cell) }
        }
        activeCells.removeAll()
        cellTier.removeAll()
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let sizeChanged = bounds.size != viewportSize
        if sizeChanged {
            viewportSize = bounds.size
            for cell in activeCells.values {
                cell.resetZoomForLayoutChange()
            }
            if work != nil {
                syncCells(forceTierRefresh: activeCells.isEmpty)
                layoutAllActiveCells()
                updateNeighborPreviews()
                renderPosition()
            }
        }
    }

    // MARK: - Spread metrics

    private func resolvedAR(_ pageIdx: Int) -> CGFloat {
        if let ar = pageAR[pageIdx], ar > 0 { return ar }
        if let ar = localAR[pageIdx], ar > 0 { return ar }
        return lastAR
    }

    private func layoutAllActiveCells() {
        guard let work, bounds.width > 0, bounds.height > 0 else { return }
        let size = bounds.size
        for (spread, cell) in activeCells {
            let pages = work.spreads[safe: spread] ?? []
            let ars = pages.map { resolvedAR($0) }
            cell.layoutPages(ars: ars, in: size)
        }
    }

    private func handleImageAspect(pageIdx: Int, aspect: CGFloat) {
        guard aspect > 0 else { return }
        localAR[pageIdx] = aspect
        lastAR = aspect
        layoutAllActiveCells()
        updateNeighborPreviews()
        renderPosition()
        // Never mutate SwiftUI @State synchronously from updateUIView /
        // cell configuration — publish on the next main-actor turn.
        Task { @MainActor [weak self] in
            self?.onImageAspect?(pageIdx, aspect)
        }
    }

    // MARK: - Render / cells

    private func currentTier(forSpread spread: Int) -> PageTier {
        let dist = abs(pos - CGFloat(spread))
        return settled && dist <= 1 ? .full : .fast
    }

    private func syncCells(forceTierRefresh: Bool) {
        guard let work else { return }
        let n = work.spreads.count
        guard n > 0, bounds.width > 0 else { return }
        let floored = Int(floor(pos))
        let ceiled = Int(ceil(pos))
        let lo = max(0, floored - 2)
        let hi = min(n - 1, ceiled + 2)
        guard lo <= hi else { return }
        var needed = Set<Int>()
        for s in lo...hi { needed.insert(s) }
        for (idx, cell) in activeCells where !needed.contains(idx) {
            activeCells.removeValue(forKey: idx)
            cellTier.removeValue(forKey: idx)
            cell.resetForReuse()
            cell.removeFromSuperview()
            if cellPool.count < 8 { cellPool.append(cell) }
        }
        let size = bounds.size
        for idx in needed {
            let tier = currentTier(forSpread: idx)
            var cell = activeCells[idx]
            let isNew = cell == nil
            if cell == nil {
                let reused = cellPool.popLast() ?? SpreadCellView()
                cell = reused
                activeCells[idx] = reused
                addSubview(reused)
            }
            guard let cell else { continue }
            let oldTier = cellTier[idx]
            if isNew || oldTier != tier || forceTierRefresh {
                cellTier[idx] = tier
                let pages = work.spreads[idx]
                cell.configure(spreadIndex: idx, pages: pages, tier: tier,
                               pager: self)
            }
            let ars = (work.spreads[idx]).map { resolvedAR($0) }
            cell.layoutPages(ars: ars, in: size)
        }
    }

    private func renderPosition() {
        guard let work, bounds.width > 0 else { return }
        let width = bounds.width
        let n = work.spreads.count
        let floored = Int(floor(pos))
        let ceiled = Int(ceil(pos))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, cell) in activeCells {
            let visible = isSpreadVisible(idx, floored: floored,
                                          ceiled: ceiled, count: n)
            cell.alpha = visible ? 1 : 0
            cell.isHidden = !visible
            cell.layer.zPosition = idx == floored ? 1 : 0
            cell.frame = CGRect(x: (pos - CGFloat(idx)) * width, y: 0,
                                width: width, height: bounds.height)
        }
        CATransaction.commit()
    }

    private func isSpreadVisible(_ idx: Int, floored: Int, ceiled: Int,
                                 count: Int) -> Bool {
        if pos < 0 { return idx == 0 }
        if pos > CGFloat(count - 1) { return idx == count - 1 }
        return idx == floored || idx == ceiled
    }

    private func refreshTiers() {
        syncCells(forceTierRefresh: false)
        renderPosition()
        updateNeighborPreviews()
        updateGestureAvailability()
    }

    private func updateDirtyTier() {
        // Called when pos changes: syncCells only configures newly needed
        // cells / changed tiers; frame updates are tiny.
        syncCells(forceTierRefresh: false)
        renderPosition()
        updateNeighborPreviews()
        updateGestureAvailability()
    }

    // MARK: - Neighbor previews (landscape single)

    private func updateNeighborPreviews() {
        guard let work, work.pageMode == .single,
              bounds.width >= bounds.height,
              bounds.width > 0, !work.spreads.isEmpty else {
            prevPreview.isHidden = true
            nextPreview.isHidden = true
            prevPreviewSpread = nil
            nextPreviewSpread = nil
            prevPreviewFrame = nil
            nextPreviewFrame = nil
            return
        }
        let n = work.spreads.count
        let (ps, ns) = ReaderWork.neighborSpreads(pos: pos, count: n)
        let curSpread = min(max(Int(pos), 0), n - 1)
        let curAR = work.spreads[safe: curSpread]?.first
            .map { resolvedAR($0) } ?? lastAR
        func resolve(_ s: Int?) -> (spread: Int, page: Int, ar: CGFloat)? {
            guard let s, let g = work.spreads[safe: s]?.first else { return nil }
            return (s, g, resolvedAR(g))
        }
        let p = resolve(ps), nx = resolve(ns)
        let frames = ReaderWork.neighborFrames(
            curAR: curAR, prevAR: p?.ar, nextAR: nx?.ar, in: bounds.size)
        configurePreview(prevPreview, info: p, frame: frames.prev, tier: currentTier(forSpread: ps ?? -1))
        configurePreview(nextPreview, info: nx, frame: frames.next, tier: currentTier(forSpread: ns ?? -1))
        prevPreviewSpread = p?.spread
        nextPreviewSpread = nx?.spread
        prevPreviewFrame = p == nil ? nil : frames.prev
        nextPreviewFrame = nx == nil ? nil : frames.next
    }

    private func configurePreview(_ view: PagePreviewView,
                                  info: (spread: Int, page: Int, ar: CGFloat)?,
                                  frame: CGRect?, tier: PageTier) {
        guard let info, let frame, let work, let urlFor else {
            view.isHidden = true
            return
        }
        view.isHidden = false
        let page = work.images[info.page]
        let full = urlFor(page, false)
        let fast = urlFor(page, true)
        view.setPage(pageIdx: info.page, fullURL: full, fastURL: fast,
                     tier: tier, fastPixelSize: PageTurnMath.fastPageWidth)
        view.frame = frame
    }

    private func neighborSpread(at location: CGPoint) -> Int? {
        let visible = bounds
        if let s = prevPreviewSpread, let f = prevPreviewFrame,
           !prevPreview.isHidden, f.intersection(visible).contains(location) {
            return s
        }
        if let s = nextPreviewSpread, let f = nextPreviewFrame,
           !nextPreview.isHidden, f.intersection(visible).contains(location) {
            return s
        }
        return nil
    }

    // MARK: - Navigation

    func snapTo(pageIdx: Int, animated: Bool) {
        guard let work, pageIdx >= 0, pageIdx < work.images.count else { return }
        dragBase = nil
        let target = work.spreadOf(pageIdx)
        guard work.spreads.indices.contains(target) else {
            applyLanding(pageIdx, in: work)
            return
        }
        let landing = work.spreads[target].first ?? pageIdx
        let targetChanged = target != posTarget
        if targetChanged {
            // A spread left behind must not keep its zoom: otherwise
            // swiping back to it flips currentSpreadZoomed() back on and
            // cancels the drag midway. Match the web: turning resets fit.
            for cell in activeCells.values {
                cell.resetZoomForLayoutChange()
            }
        }
        if animated {
            // Long jumps (slider / overview / End key) should not flash
            // through every intermediate spread and start a load for each.
            // Teleport to two spreads before the target, then animate the
            // final stretch.
            let delta = CGFloat(target) - pos
            if abs(delta) > 2 {
                stopChase()
                posAnimating = false
                pos = CGFloat(target) - (delta > 0 ? 2 : -2)
                settled = false
                syncCells(forceTierRefresh: false)
                renderPosition()
                updateNeighborPreviews()
            }
            animatePos(to: target)
        } else {
            stopChase()
            posTarget = target
            pos = CGFloat(target)
            posAnimating = false
            settled = true
        }
        applyLanding(landing, in: work)
        if !animated || (!targetChanged && !posAnimating) {
            settled = true
            refreshTiers()
        } else {
            syncCells(forceTierRefresh: false)
            renderPosition()
            updateNeighborPreviews()
        }
        updateGestureAvailability()
        if targetChanged { turnFeedback.selectionChanged() }
    }

    private func applyLanding(_ idx: Int, in work: ReaderWork) {
        targetIdx = idx
        onLanding?(idx)
        prefetch(around: idx, in: work)
    }

    private func turn(_ dir: Int, crossChapter: Bool = true) {
        guard let work, !work.spreads.isEmpty else { return }
        let current = work.spreadOf(targetIdx)
        var target = dir > 0 ? current + 1 : current - 1
        if !crossChapter {
            let info = work.chapterInfo(at: targetIdx)
            let range = work.chapterSpreadRange(info.chapterIdx)
            target = min(max(target, range.lo), range.hi)
            if target == current { return }
        }
        guard work.spreads.indices.contains(target),
              let first = work.spreads[target].first else { return }
        snapTo(pageIdx: first, animated: true)
    }

    private func applyLandingIfNeeded(_ target: Int, in work: ReaderWork) {
        guard target != posTarget,
              let landing = work.spreads[safe: target]?.first else { return }
        applyLanding(landing, in: work)
        turnFeedback.selectionChanged()
    }

    // MARK: - Chase animation (CADisplayLink @ up to 120 Hz)

    private func animatePos(to target: Int) {
        posTarget = target
        if pos == CGFloat(target) {
            stopChase()
            posAnimating = false
            settled = true
            refreshTiers()
            updateNeighborPreviews()
            return
        }
        posAnimating = true
        settled = false
        syncCells(forceTierRefresh: false)
        renderPosition()
        updateNeighborPreviews()
        startChaseIfNeeded()
    }

    private func startChaseIfNeeded() {
        guard chaseLink == nil else { return }
        chaseLastTime = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(chaseTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        chaseLink = link
    }

    private func stopChase() {
        chaseLink?.invalidate()
        chaseLink = nil
    }

    @objc private func chaseTick(_ link: CADisplayLink) {
        guard posAnimating else {
            stopChase()
            return
        }
        let now = link.timestamp
        let dt = min(max(now - chaseLastTime, 0), 0.2)
        chaseLastTime = now
        stepPos(dt: dt)
        updateDirtyTier()
        if pos == CGFloat(posTarget) {
            finishChase()
        }
    }

    private func stepPos(dt: TimeInterval) {
        let diff = CGFloat(posTarget) - pos
        let dist = abs(diff)
        if dist < 0.02 {
            pos = CGFloat(posTarget)
            return
        }
        let scaled = PageTurnMath.chaseSpreadsPerSecond
            * min(max(dist / 3, 1), 10)
        let speed = min(scaled, dist / 0.12)
        pos += (diff > 0 ? 1 : -1) * min(speed * CGFloat(dt), dist)
    }

    private func finishChase() {
        stopChase()
        posAnimating = false
        pos = CGFloat(posTarget)
        settled = true
        refreshTiers()
        updateNeighborPreviews()
        updateGestureAvailability()
    }

    // MARK: - Gestures

    private func currentSpreadZoomed() -> Bool {
        guard let work, !work.spreads.isEmpty else { return false }
        let s = min(max(Int(pos), 0), work.spreads.count - 1)
        return activeCells[s]?.isZoomed == true
    }

    private func updateGestureAvailability() {
        let allow = !pinchActive && !currentSpreadZoomed()
        if panRecognizer.isEnabled != allow {
            panRecognizer.isEnabled = allow
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        var v: UIView? = touch.view
        while let current = v {
            if current is UIControl { return false }
            if current === self { break }
            v = current.superview
        }
        if gestureRecognizer === panRecognizer,
           pinchActive || currentSpreadZoomed() {
            return false
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Pager pan must coexist with the page scroll view's pinch and
        // (at 1x, no-op) pan recognizers: UIKit keeps the scroll view's
        // zoom machinery alive only while its pan stays enabled.
        guard gestureRecognizer === panRecognizer else { return false }
        return other is UIPinchGestureRecognizer || other is UIPanGestureRecognizer
    }

    @objc private func handleTap(_ gr: UITapGestureRecognizer) {
        guard let work, gr.state == .ended else { return }
        let loc = gr.location(in: self)
        if let spread = neighborSpread(at: loc),
           let first = work.spreads[safe: spread]?.first {
            snapTo(pageIdx: first, animated: true)
            return
        }
        let frac = Double(loc.x / max(bounds.width, 1))
        switch zoneAction(frac: frac, tapForwardLeft: tapForwardLeft) {
        case .turn(let d):
            turn(d)
        case .toggleChrome:
            onToggleChrome?()
        }
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        guard let work else { return }
        let n = work.spreads.count
        guard n > 0 else { return }
        if pinchActive {
            if gr.state == .ended || gr.state == .cancelled || gr.state == .failed,
               dragBase != nil {
                dragBase = nil
                animatePos(to: posTarget)
            }
            return
        }
        switch gr.state {
        case .began:
            dragBase = nil
        case .changed:
            let t = gr.translation(in: self)
            if dragBase == nil {
                guard !currentSpreadZoomed(),
                      PageTurnMath.dragDirection(dx: t.x, dy: t.y) != nil else {
                    return
                }
                if posAnimating {
                    // Grab a turn mid-animation instead of dropping the
                    // whole swipe: retarget from the current interpolated
                    // position so the finger takes over seamlessly.
                    stopChase()
                    posAnimating = false
                    posTarget = Int(pos.rounded())
                }
                dragBase = pos
                dragTransBase = t.x
                settled = false
                syncCells(forceTierRefresh: false)
            }
            guard let base = dragBase else { return }
            let raw = base + PageTurnMath.dragDelta(
                dx: t.x - dragTransBase, viewWidth: bounds.width)
            pos = PageTurnMath.rangeClamp(raw, lo: 0, hi: n - 1)
            updateDirtyTier()
        case .ended:
            guard let base = dragBase else { return }
            dragBase = nil
            let t = gr.translation(in: self)
            let v = gr.velocity(in: self)
            let relDx = t.x - dragTransBase
            let predicted = relDx + v.x * 0.25
            pos = PageTurnMath.rangeClamp(
                base + PageTurnMath.dragDelta(dx: relDx, viewWidth: bounds.width),
                lo: 0, hi: n - 1)
            let commit = PageTurnMath.commitDirection(
                translation: relDx, predicted: predicted,
                viewWidth: bounds.width)
            var target = posTarget
            if let dir = commit {
                var tInt = dir > 0 ? Int(pos.rounded(.up))
                    : Int(pos.rounded(.down))
                if CGFloat(tInt) == pos { tInt += dir }
                target = min(max(tInt, 0), n - 1)
            }
            applyLandingIfNeeded(target, in: work)
            animatePos(to: target)
        case .cancelled, .failed:
            guard dragBase != nil else { return }
            dragBase = nil
            animatePos(to: posTarget)
        default:
            break
        }
    }

    // MARK: - Prefetch

    private func prefetch(around idx: Int, in work: ReaderWork) {
        guard let urlFor else { return }
        let n = work.spreads.count
        guard n > 0 else { return }
        let cur = work.spreadOf(idx)
        var fullURLs: [URL] = []
        var fastURLs: [URL] = []
        let fastPixel = PageTurnMath.fastPageWidth

        func addSpread(_ s: Int, full: Bool) {
            guard work.spreads.indices.contains(s) else { return }
            for pageIdx in work.spreads[s] {
                let page = work.images[pageIdx]
                guard let url = urlFor(page, !full) else { continue }
                if full { fullURLs.append(url) } else { fastURLs.append(url) }
            }
        }
        // Current ±1 full fidelity (settled neighborhood), then fast
        // renditions further ahead so flips never wait on a full decode.
        for d in -1...1 { addSpread(cur + d, full: true) }
        for d in 2...5 { addSpread(cur + d, full: false) }
        for d in -3 ... -2 { addSpread(cur + d, full: false) }
        let loader = RemoteImageLoader.shared
        loader.prefetch(fullURLs, maxPixelSize: nil, priority: .utility,
                        replace: true)
        loader.prefetch(fastURLs, maxPixelSize: fastPixel, priority: .utility,
                        replace: false)
    }

    // MARK: - Calls from cells

    func cellZoomChanged(spreadDidChange: Bool) {
        _ = spreadDidChange
        updateGestureAvailability()
    }

    func cellPinchState(active: Bool) {
        guard pinchActive != active else { return }
        pinchActive = active
        if active, dragBase != nil {
            dragBase = nil
            animatePos(to: posTarget)
        }
        updateGestureAvailability()
    }

    func cellPinchOut() {
        onPinchOut?()
    }

    func cellPageAspect(pageIdx: Int, aspect: CGFloat) {
        handleImageAspect(pageIdx: pageIdx, aspect: aspect)
    }

    func urlForPage(_ page: PageRef) -> (full: URL?, fast: URL?) {
        (urlFor?(page, false), urlFor?(page, true))
    }
}

// MARK: - Spread cell

@MainActor
final class SpreadCellView: UIView {
    private var spreadIndex = -1
    private var pageIDs: [Int] = []
    private var currentTier: PageTier = .fast
    private let pageViews = [ZoomablePageView(), ZoomablePageView()]
    private weak var pager: ReaderPagerUIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        for pv in pageViews {
            pv.isHidden = true
            addSubview(pv)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    var isZoomed: Bool {
        pageViews.contains { !$0.isHidden && $0.isZoomed }
    }

    func configure(spreadIndex: Int, pages: [Int], tier: PageTier,
                   pager: ReaderPagerUIView) {
        self.pager = pager
        self.spreadIndex = spreadIndex
        self.pageIDs = pages
        self.currentTier = tier
        for i in 0..<pageViews.count {
            let pv = pageViews[i]
            if i < pages.count {
                pv.isHidden = false
                let pageIdx = pages[i]
                let page = pager.pageRef(at: pageIdx)
                let urls = pager.urlForPage(page)
                pv.setPage(
                    pageIdx: pageIdx,
                    fullURL: urls.full, fastURL: urls.fast,
                    tier: tier, fullPixelSize: nil,
                    fastPixelSize: PageTurnMath.fastPageWidth,
                    onAspect: { [weak pager] idx, ar in
                        pager?.cellPageAspect(pageIdx: idx, aspect: ar)
                    },
                    onZoomChange: { [weak self] zoomed in
                        guard let self else { return }
                        self.pager?.cellZoomChanged(spreadDidChange: zoomed)
                    },
                    onPinchOut: { [weak pager] in
                        pager?.cellPinchOut()
                    },
                    onPinchState: { [weak pager] active in
                        pager?.cellPinchState(active: active)
                    })
            } else {
                pv.reset()
                pv.isHidden = true
            }
        }
    }

    func layoutPages(ars: [CGFloat], in size: CGSize) {
        guard !pageIDs.isEmpty, size.width > 0, size.height > 0 else { return }
        let gap: CGFloat = 5
        let effectiveARs = ars.isEmpty ? [0.7] : ars
        let fit = ReaderWork.spreadFit(ars: effectiveARs, gap: gap, in: size)
        let originY = (size.height - fit.height) / 2
        let left = (size.width - fit.width) / 2
        var rightEdge = left + fit.width
        let count = min(pageIDs.count, pageViews.count)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<count {
            let ar = i < effectiveARs.count ? effectiveARs[i] : 0.7
            let w = ar * fit.height
            let x = rightEdge - w
            let frame = CGRect(x: x, y: originY, width: w, height: fit.height)
            let pv = pageViews[i]
            if pv.frame != frame {
                pv.frame = frame
            }
            pv.setNeedsLayout()
            rightEdge = x - gap
        }
        CATransaction.commit()
    }

    func resetZoomForLayoutChange() {
        for pv in pageViews where !pv.isHidden {
            pv.resetZoom()
        }
    }

    func resetForReuse() {
        for pv in pageViews {
            pv.reset()
            pv.isHidden = true
        }
        pageIDs = []
        spreadIndex = -1
        pager = nil
    }
}

// MARK: - Zoomable page (UIScrollView + UIImageView, no SwiftUI hosting)

@MainActor
final class ZoomablePageView: UIScrollView, UIScrollViewDelegate,
                             UIGestureRecognizerDelegate {
    private let imageView = UIImageView()
    private let placeholderIcon = UIImageView()
    private let failureIcon = UIImageView()
    private let retryButton = UIButton(type: .system)
    private let customPinch = UIPinchGestureRecognizer()
    private var pinchStartZoom: CGFloat = 1

    private var pageIdx = -1
    private var fullURL: URL?
    private var fastURL: URL?
    private var fullPixelSize: Int?
    private var fastPixelSize: Int = PageTurnMath.fastPageWidth
    private var tier: PageTier = .fast

    private var loadedURL: URL?
    private var displayIsFallback = false
    private var imageTask: Task<Void, Never>?
    private var token = 0
    private var currentRequestURL: URL?
    private var currentRequestPixel: Int?
    private var failed = false

    private var onAspect: ((Int, CGFloat) -> Void)?
    private var onZoomChange: ((Bool) -> Void)?
    private var onPinchOut: (() -> Void)?
    private var onPinchState: ((Bool) -> Void)?
    private var zoomedState = false
    private var pinchActiveState = false
    private var lastBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        bouncesZoom = true
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        bounces = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        delaysContentTouches = false
        canCancelContentTouches = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.isUserInteractionEnabled = true
        imageView.isAccessibilityElement = false
        addSubview(imageView)

        placeholderIcon.contentMode = .center
        placeholderIcon.tintColor = UIColor(white: 0.5, alpha: 1)
        placeholderIcon.image = UIImage(
            systemName: "book.closed",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        placeholderIcon.isAccessibilityElement = false
        addSubview(placeholderIcon)

        failureIcon.contentMode = .center
        failureIcon.tintColor = .systemOrange
        failureIcon.image = UIImage(
            systemName: "exclamationmark.triangle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        failureIcon.isHidden = true
        failureIcon.isAccessibilityElement = false
        addSubview(failureIcon)

        var retryConfig = UIButton.Configuration.filled()
        retryConfig.title = "再読み込み"
        retryConfig.baseBackgroundColor = UIColor(white: 0.25, alpha: 1)
        retryConfig.baseForegroundColor = .white
        retryConfig.contentInsets = NSDirectionalEdgeInsets(
            top: 6, leading: 12, bottom: 6, trailing: 12)
        retryConfig.titleTextAttributesTransformer =
            UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .preferredFont(forTextStyle: .caption2)
                return out
            }
        retryButton.configuration = retryConfig
        retryButton.layer.cornerRadius = 8
        retryButton.clipsToBounds = true
        retryButton.isHidden = true
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)
        addSubview(retryButton)

        panGestureRecognizer.isEnabled = false
        // Drive zoom with our own pinch recognizer. UIScrollView's built-in
        // pinch stays disabled so manual setZoomScale anchoring is the
        // single source of truth (and pager swipes stay live at 1x).
        pinchGestureRecognizer?.isEnabled = false
        customPinch.delegate = self
        customPinch.cancelsTouchesInView = false
        customPinch.addTarget(self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(customPinch)
    }

    required init?(coder: NSCoder) { fatalError() }

    var isZoomed: Bool { zoomScale > 1.02 }

    func reset() {
        token += 1
        imageTask?.cancel()
        imageTask = nil
        pageIdx = -1
        fullURL = nil
        fastURL = nil
        loadedURL = nil
        currentRequestURL = nil
        currentRequestPixel = nil
        displayIsFallback = false
        failed = false
        imageView.image = nil
        placeholderIcon.isHidden = false
        failureIcon.isHidden = true
        retryButton.isHidden = true
        onAspect = nil
        onZoomChange = nil
        onPinchOut = nil
        onPinchState = nil
        if zoomScale != 1 {
            setZoomScale(1, animated: false)
        }
        zoomedState = false
        pinchActiveState = false
        pinchStartZoom = 1
        panGestureRecognizer.isEnabled = false
        contentInset = .zero
        contentOffset = .zero
        if bounds.size.width > 0, bounds.size.height > 0 {
            imageView.transform = .identity
            imageView.frame = bounds
            contentSize = bounds.size
        }
    }

    func resetZoom() {
        if zoomScale != 1 {
            setZoomScale(1, animated: false)
        }
        contentOffset = .zero
        contentInset = .zero
        if bounds.size.width > 0, bounds.size.height > 0 {
            imageView.transform = .identity
            imageView.frame = bounds
            contentSize = bounds.size
        }
        panGestureRecognizer.isEnabled = false
        pinchActiveState = false
        pinchStartZoom = 1
        if zoomedState {
            zoomedState = false
            onZoomChange?(false)
        }
    }

    func setPage(pageIdx: Int,
                 fullURL: URL?,
                 fastURL: URL?,
                 tier: PageTier,
                 fullPixelSize: Int?,
                 fastPixelSize: Int,
                 onAspect: @escaping (Int, CGFloat) -> Void,
                 onZoomChange: @escaping (Bool) -> Void,
                 onPinchOut: @escaping () -> Void,
                 onPinchState: @escaping (Bool) -> Void) {
        let pageChanged = pageIdx != self.pageIdx
        if pageChanged {
            reset()
            self.pageIdx = pageIdx
        }
        self.onAspect = onAspect
        self.onZoomChange = onZoomChange
        self.onPinchOut = onPinchOut
        self.onPinchState = onPinchState
        self.fullURL = fullURL
        self.fastURL = fastURL
        self.fullPixelSize = fullPixelSize
        self.fastPixelSize = fastPixelSize
        self.tier = tier
        loadSuitableImage()
    }

    private func loadSuitableImage() {
        let preferredURL: URL?
        let preferredPixel: Int?
        switch tier {
        case .full:
            preferredURL = fullURL
            preferredPixel = fullPixelSize
        case .fast:
            preferredURL = fastURL ?? fullURL
            preferredPixel = fastPixelSize
        }
        guard let preferredURL else {
            token += 1
            imageTask?.cancel()
            imageTask = nil
            currentRequestURL = nil
            imageView.image = nil
            loadedURL = nil
            placeholderIcon.isHidden = false
            failureIcon.isHidden = true
            retryButton.isHidden = true
            return
        }

        let loader = RemoteImageLoader.shared
        // Already displaying this exact URL (or a full-res image while
        // moving at fast tier) — nothing to do.
        if let loadedURL {
            if loadedURL == preferredURL { return }
            if tier == .fast, loadedURL == fullURL, !displayIsFallback {
                return
            }
        }
        // Same request already in flight.
        if currentRequestURL == preferredURL,
           currentRequestPixel == preferredPixel,
           imageTask != nil, !failed {
            return
        }
        // Moving at fast tier while the sharper full rendition is already
        // in flight: keep that request instead of starting a second fetch.
        if tier == .fast, let fullURL, let currentRequestURL,
           currentRequestURL == fullURL, imageTask != nil, !failed,
           imageView.image == nil {
            return
        }
        // Fast tier can reuse an already-cached full-res rendition.
        if tier == .fast, let fullURL,
           let cachedFull = loader.image(for: fullURL, maxPixelSize: fullPixelSize) {
            apply(image: cachedFull, url: fullURL, fallback: false)
            return
        }
        // Synchronous cache hit paints on this frame.
        if let cached = loader.image(for: preferredURL,
                                     maxPixelSize: preferredPixel) {
            apply(image: cached, url: preferredURL, fallback: false)
            return
        }
        // Full tier: keep showing the fast rendition while the sharper
        // image loads so settling never flashes a placeholder.
        if tier == .full, imageView.image == nil, let fastURL,
           let cachedFast = loader.image(for: fastURL, maxPixelSize: fastPixelSize) {
            apply(image: cachedFast, url: fastURL, fallback: true)
        }
        startLoad(url: preferredURL, pixelSize: preferredPixel)
    }

    private func startLoad(url: URL, pixelSize: Int?) {
        imageTask?.cancel()
        token += 1
        let myToken = token
        currentRequestURL = url
        currentRequestPixel = pixelSize
        failed = false
        failureIcon.isHidden = true
        retryButton.isHidden = true
        if imageView.image == nil {
            placeholderIcon.isHidden = false
        }
        let loader = RemoteImageLoader.shared
        imageTask = Task { @MainActor [weak self] in
            let image = await loader.load(
                url, maxPixelSize: pixelSize, priority: .userInitiated)
            guard let self, !Task.isCancelled,
                  self.token == myToken,
                  self.currentRequestURL == url else { return }
            self.imageTask = nil
            if let image {
                self.apply(image: image, url: url, fallback: false)
            } else if self.imageView.image == nil {
                self.failed = true
                self.placeholderIcon.isHidden = true
                self.failureIcon.isHidden = false
                self.retryButton.isHidden = false
            }
        }
    }

    private func apply(image: UIImage, url: URL, fallback: Bool) {
        imageView.image = image
        loadedURL = url
        displayIsFallback = fallback
        placeholderIcon.isHidden = true
        failureIcon.isHidden = true
        retryButton.isHidden = true
        failed = false
        if let onAspect, pageIdx >= 0 {
            let ar = image.size.width / max(image.size.height, 1)
            onAspect(pageIdx, ar)
        }
    }

    @objc private func retryTapped() {
        guard let url = currentRequestURL ?? fastURL ?? fullURL else { return }
        let pixel = currentRequestPixel ?? (tier == .full ? fullPixelSize : fastPixelSize)
        startLoad(url: url, pixelSize: pixel)
    }

    // MARK: UIScrollViewDelegate / zoom

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateInsets()
        let zoomed = zoomScale > 1.02
        panGestureRecognizer.isEnabled = zoomed && !pinchActiveState
        if zoomed != zoomedState {
            zoomedState = zoomed
            onZoomChange?(zoomed)
        }
    }

    private func updateInsets() {
        let dx = max(0, (bounds.size.width - contentSize.width) / 2)
        let dy = max(0, (bounds.size.height - contentSize.height) / 2)
        let insets = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
        if contentInset != insets {
            contentInset = insets
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other is UIPinchGestureRecognizer || other is UIPanGestureRecognizer
    }

    @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
        let active = gr.state == .began || gr.state == .changed
        if active != pinchActiveState {
            pinchActiveState = active
            panGestureRecognizer.isEnabled = false
            onPinchState?(active)
        }
        switch gr.state {
        case .began:
            pinchStartZoom = zoomScale
        case .changed:
            let target = min(max(pinchStartZoom * gr.scale, 1),
                             maximumZoomScale)
            guard target > 1 else { break }
            // `location(in: self)` is in the scroll view's bounds space
            // (already includes contentOffset). Convert to a viewport
            // point before anchoring, or the offset gets added twice and
            // the zoom center drifts toward the bottom-right.
            let boundsPoint = gr.location(in: self)
            let viewportPoint = CGPoint(
                x: boundsPoint.x - contentOffset.x,
                y: boundsPoint.y - contentOffset.y)
            let oldScale = max(zoomScale, 0.001)
            let newOffset = PageTurnMath.zoomContentOffset(
                contentOffset: contentOffset,
                viewportPoint: viewportPoint,
                oldScale: oldScale,
                newScale: target)
            setZoomScale(target, animated: false)
            contentOffset = clampedOffset(newOffset, scale: target)
        case .ended, .cancelled:
            if gr.state == .ended, gr.scale < 0.75, zoomScale <= 1.05 {
                setZoomScale(1, animated: false)
                onPinchOut?()
            } else if zoomScale <= 1.05 {
                setZoomScale(1, animated: false)
            }
            pinchStartZoom = zoomScale
            panGestureRecognizer.isEnabled = zoomScale > 1.02
        default:
            break
        }
    }

    private func clampedOffset(_ offset: CGPoint, scale: CGFloat) -> CGPoint {
        let minX: CGFloat = 0
        let minY: CGFloat = 0
        let maxX = max(minX, bounds.width * scale - bounds.width)
        let maxY = max(minY, bounds.height * scale - bounds.height)
        return CGPoint(x: min(max(offset.x, minX), maxX),
                       y: min(max(offset.y, minY), maxY))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            if zoomScale != 1 {
                setZoomScale(1, animated: false)
                if zoomedState {
                    zoomedState = false
                    onZoomChange?(false)
                }
                panGestureRecognizer.isEnabled = false
            }
            imageView.transform = .identity
            imageView.frame = bounds
            if contentSize != bounds.size { contentSize = bounds.size }
        }
        if zoomScale == 1 && imageView.frame != bounds {
            imageView.transform = .identity
            imageView.frame = bounds
            if contentSize != bounds.size { contentSize = bounds.size }
        }
        placeholderIcon.frame = bounds
        failureIcon.frame = CGRect(x: 0, y: bounds.midY - 36,
                                   width: bounds.width, height: 28)
        retryButton.frame = CGRect(x: bounds.midX - 52, y: bounds.midY + 4,
                                   width: 104, height: 32)
        updateInsets()
    }
}

// MARK: - Neighbor preview image view

@MainActor
final class PagePreviewView: UIView {
    private let imageView = UIImageView()
    private let placeholder = UIImageView()
    private var pageIdx = -1
    private var loadedURL: URL?
    private var requestURL: URL?
    private var task: Task<Void, Never>?
    private var token = 0
    private var tier: PageTier = .full

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = false
        addSubview(imageView)
        placeholder.contentMode = .center
        placeholder.tintColor = UIColor(white: 0.28, alpha: 1)
        placeholder.image = UIImage(
            systemName: "book.closed",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular))
        placeholder.isAccessibilityElement = false
        addSubview(placeholder)
    }

    required init?(coder: NSCoder) { fatalError() }

    func prepare() {
        // no-op: previews are kept warm
    }

    func reset() {
        token += 1
        task?.cancel()
        task = nil
        imageView.image = nil
        loadedURL = nil
        requestURL = nil
        pageIdx = -1
        placeholder.isHidden = false
    }

    func setPage(pageIdx: Int, fullURL: URL?, fastURL: URL?,
                 tier: PageTier, fastPixelSize: Int) {
        let targetURL = tier == .full ? fullURL : (fastURL ?? fullURL)
        let samePage = pageIdx == self.pageIdx
        if samePage {
            if let loadedURL, loadedURL == targetURL { return }
            if tier == .fast, let loadedURL, loadedURL == fullURL { return }
        } else {
            token += 1
            task?.cancel()
            task = nil
            imageView.image = nil
            loadedURL = nil
            requestURL = nil
            self.pageIdx = pageIdx
            placeholder.isHidden = false
        }
        self.tier = tier
        guard let url = targetURL else { return }
        if loadedURL == url { return }
        let pixel = tier == .fast ? fastPixelSize : nil
        let loader = RemoteImageLoader.shared
        if let cached = loader.image(for: url, maxPixelSize: pixel) {
            apply(cached, url: url)
            return
        }
        if requestURL == url, task != nil { return }
        task?.cancel()
        token += 1
        let myToken = token
        requestURL = url
        task = Task { @MainActor [weak self] in
            let image = await loader.load(url, maxPixelSize: pixel, priority: .utility)
            guard let self, !Task.isCancelled, self.token == myToken else { return }
            self.task = nil
            guard let image else { return }
            self.apply(image, url: url)
        }
    }

    private func apply(_ image: UIImage, url: URL) {
        imageView.image = image
        loadedURL = url
        placeholder.isHidden = true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        placeholder.frame = bounds
    }
}

extension ReaderPagerUIView {
    func pageRef(at index: Int) -> PageRef {
        work?.images[safe: index] ?? PageRef(name: "", folder: "")
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
