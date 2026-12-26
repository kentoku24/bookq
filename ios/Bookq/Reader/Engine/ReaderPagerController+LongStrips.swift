import BookqCore
import UIKit

/// Long strips in the paging engine: the strip being read scrolls inside its
/// slot; the pager around it stays as it is.
extension ReaderPagerController: LongStripViewDelegate {
    /// The strip being read (or turned to); nil on any other page.
    var currentStripView: LongStripView? { spreadViews[focusSpread]?.stripView }

    func isStrip(_ s: Int) -> Bool {
        session.work?.longStrip(inSpread: s) != nil
    }

    var isLongStripMoving: Bool {
        currentStripView.map { $0.isMoving || $0.isStepping } ?? false
    }

    func scrollStrip(to offset: CGFloat, animated: Bool) {
        if let view = currentStripView,
           view.scroll(to: offset, animated: animated && !isReduceMotionEnabled()) {
            session.stripRested()
        }
        updateAccessibility()
    }

    /// A strip is wide enough to read, and two fingers on it only ever mean
    /// the page list.
    func updateZoomLimit() {
        let limit = isStrip(focusSpread) ? zoomScrollView.minimumZoomScale : Self.maxZoom
        if zoomScrollView.maximumZoomScale != limit { zoomScrollView.maximumZoomScale = limit }
    }

    /// Each strip where a turn would enter it, now that the reader is
    /// somewhere else.
    func placeStrips() {
        for s in spreadViews.keys { placeStrip(inSpread: s) }
    }

    /// `isCalled`: the session has given the page its place just now. That
    /// outweighs the finger that has it, or its glide.
    func placeStrip(inSpread s: Int, isCalled: Bool = false) {
        guard let strip = spreadViews[s]?.stripView, let page = strip.content?.page,
              let offset = session.strips.offset(ofPage: page) else { return }
        if page == session.currentIdx, !(isCalled && strip.isMoving) {
            strip.settle(at: offset)
        } else {
            // Nobody has it in hand, or is to have it any longer.
            strip.scroll(to: offset, animated: false)
        }
    }

    // MARK: LongStripViewDelegate

    var isFingerLifting: Bool { tapRecognizer.isReleasing }

    func longStripMoved(_ view: LongStripView) {
        guard view === currentStripView, view.content?.page == session.currentIdx else { return }
        if view.isDraggedPastTap {
            tapRecognizer.fingerDragged(
                at: view.scrollView.panGestureRecognizer.location(in: self.view))
        }
        let before = session.stripDepthText
        session.stripMoved(to: view.offset, hidesChrome: view.isDrag)
        if session.stripDepthText != before { updateAccessibility() }
    }

    func longStripRested(_ view: LongStripView) {
        guard view.content?.page == session.currentIdx else { return }
        session.stripRested()
        updateAccessibility()
    }
}
