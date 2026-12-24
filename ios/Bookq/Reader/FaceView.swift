import BookqCore
import UIKit

/// One leaf on screen: one or two pages, enlarged and moved around together.
@MainActor
final class FaceView: UIView, UIScrollViewDelegate {
    let scroll = FaceScrollView()
    private let canvas = UIView()
    private var pages: [PageView] = []
    private var end: EndView?

    private(set) var leaf: Leaf?
    private(set) var layout: FaceLayout?
    private(set) var stops: [CGPoint] = [.zero]
    /// The stop reached so far, in reading order; nil before the first look.
    private var stop: Int?
    private var book: LoadedBook?
    /// The proportions this was laid out with.
    private var aspects: [Double] = []

    /// Better known by now than when this was laid out.
    func isMisshapen(_ session: ReadingSession) -> Bool {
        guard let leaf, !leaf.isEnd, let all = session[leaf.book]?.book.pages, all.indices.contains(leaf.face.last) else { return false }
        return zip(leaf.face.pages.map { all[$0].aspect }, aspects).contains { abs($0 / $1 - 1) > 0.01 }
    }

    /// The reader let go after pinching.
    var onZoom: ((CGFloat) -> Void)?
    var onPinch: (() -> Void)?
    var onWidth: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.frame = bounds
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.alwaysBounceVertical = false
        scroll.alwaysBounceHorizontal = false
        scroll.bounces = false
        scroll.bouncesZoom = true
        scroll.scrollsToTop = false
        scroll.delaysContentTouches = false
        addSubview(scroll)
        scroll.addSubview(canvas)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// How wide this leaf is right now, for its distance to the next one.
    var shownWidth: CGFloat {
        guard let layout else { return bounds.width }
        return min(bounds.width, layout.size.width * scroll.zoomScale)
    }

    func show(_ leaf: Leaf, _ session: ReadingSession, zoom: CGFloat, fromEnd: Bool = false) {
        let b = session[leaf.book]
        self.leaf = leaf
        book = b
        stop = nil
        end?.removeFromSuperview()
        end = nil
        if leaf.isEnd {
            for p in pages { p.removeFromSuperview() }
            pages = []
            layout = nil
            stops = [.zero]
            scroll.setZoomScale(1, animated: false)
            scroll.contentSize = bounds.size
            scroll.isScrollEnabled = false
            scroll.pinchGestureRecognizer?.isEnabled = false
            let e = EndView(frame: bounds)
            e.show(work: session.work.title, last: session.label(leaf.book))
            addSubview(e)
            end = e
            return
        }
        guard let b else { return }
        let scale = max(traitCollection.displayScale, 1)
        let l = FaceLayout(face: leaf.face, pages: b.book.pages, cropping: b.cropping,
                           in: bounds.size, hairline: 1 / scale, amongPairs: session.paired)
        layout = l
        aspects = leaf.face.pages.map { b.book.pages[$0].aspect }
        scroll.pinchGestureRecognizer?.isEnabled = true
        scroll.setZoomScale(1, animated: false)
        canvas.transform = .identity
        canvas.frame = CGRect(origin: .zero, size: l.size)
        scroll.contentSize = l.size
        while pages.count > l.pages.count { pages.removeLast().removeFromSuperview() }
        while pages.count < l.pages.count {
            let p = PageView()
            canvas.addSubview(p)
            pages.append(p)
        }
        for (view, f) in zip(pages, l.pages) {
            // On whole pixels, so that a picture drawn at its size lands 1:1.
            let x0 = (f.frame.minX * scale).rounded() / scale, x1 = (f.frame.maxX * scale).rounded() / scale
            let y1 = (f.frame.maxY * scale).rounded() / scale
            view.frame = CGRect(x: x0, y: 0, width: x1 - x0, height: y1)
            view.set(ref: b.refs[f.page], number: f.page + 1, crop: f.crop)
        }
        setZoom(zoom, fromEnd: fromEnd)
    }

    func setZoom(_ zoom: CGFloat, fromEnd: Bool = false) {
        guard let layout, let book else { return }
        if abs(scroll.zoomScale - zoom) > 0.001 { scroll.setZoomScale(zoom, animated: false) }
        stops = layout.stops(zoom: zoom, in: bounds.size, pages: book.book.pages)
        stop = fromEnd ? stops.count - 1 : 0
        center()
        scroll.contentOffset = offset(stops[stop!])
        settleScrolling()
    }

    private func settleScrolling() {
        let c = scroll.contentSize
        scroll.isScrollEnabled = c.width > bounds.width + 0.5 || c.height > bounds.height + 0.5
    }

    private func center() {
        let c = scroll.contentSize, scale = max(traitCollection.displayScale, 1)
        let x = (max(0, bounds.width - c.width) / 2 * scale).rounded(.down) / scale
        let y = (max(0, bounds.height - c.height) / 2 * scale).rounded(.down) / scale
        let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if scroll.contentInset != inset { scroll.contentInset = inset }
    }

    private func offset(_ stop: CGPoint) -> CGPoint {
        let i = scroll.contentInset
        return CGPoint(x: i.left > 0 ? -i.left : stop.x, y: i.top > 0 ? -i.top : stop.y)
    }

    // MARK: Reading while enlarged

    /// Go on to the next part of the face. False when there is none.
    func step(_ by: Int) -> Bool {
        guard stops.count > 1, !scroll.isZooming else { return false }
        let from = stop ?? 0
        let to = from + by
        guard stops.indices.contains(to) else { return false }
        stop = to
        UIView.animate(springDuration: 0.32, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.scroll.contentOffset = self.offset(self.stops[to])
        }
        return true
    }

    /// Follow a reader who moves the page by hand: on to the next stop when it
    /// comes near, so that a tap goes on from what has been read. Two halves
    /// of a spread can share a place on screen; the order tells them apart.
    private func followFinger() {
        guard stops.count > 1 else { return }
        func far(_ i: Int) -> CGFloat {
            let o = scroll.contentOffset, s = offset(stops[i])
            return max(abs(s.x - o.x) / bounds.width, abs(s.y - o.y) / bounds.height)
        }
        let now = min(stop ?? 0, stops.count - 1)
        if now + 1 < stops.count, far(now + 1) < 0.12 {
            stop = now + 1
        } else if far(now) > 0.5, let near = stops.indices.min(by: { far($0) < far($1) }), far(near) < 0.12 {
            stop = near
        }
    }

    private func nearestStop() -> Int {
        let o = scroll.contentOffset
        return stops.indices.min {
            hypot(stops[$0].x - o.x, stops[$0].y - o.y) < hypot(stops[$1].x - o.x, stops[$1].y - o.y)
        } ?? 0
    }

    /// Whether a finger moving sideways has nothing left to uncover here.
    func isAtEdge(movingRight: Bool) -> Bool {
        guard scroll.isScrollEnabled, scroll.contentSize.width > bounds.width + 0.5 else { return true }
        return movingRight ? scroll.contentOffset.x <= 0.5
            : scroll.contentOffset.x >= scroll.contentSize.width - bounds.width - 0.5
    }

    var isEnlarged: Bool { scroll.isScrollEnabled }

    // MARK: Pictures

    /// The pictures this face needs, the page read first in front. Up to
    /// `sharpness` times the size at which the whole face fits.
    func keys(tone: Tone, sharpness: CGFloat) -> [Pictures.Key] {
        pages.compactMap { $0.key(tone: tone, sharpness: sharpness) }
    }

    func update(_ pictures: Pictures, _ previews: Previews, tone: Tone, sharpness: CGFloat, animated: Bool) {
        guard let book, !leaf!.isEnd else { return }
        for (view, f) in zip(pages, layout?.pages ?? []) {
            view.update(pictures, tone: tone, sharpness: sharpness, animated: animated) {
                previews.image(book, f.page, tone: tone)
            }
        }
    }

    /// Every page is there at full quality.
    var isSharp: Bool { end != nil || (!pages.isEmpty && pages.allSatisfy(\.isSharp)) }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { end == nil ? canvas : nil }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        if let s = scroll.pinchGestureRecognizer?.state, s == .began || s == .changed { onPinch?() }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        center()
        onWidth?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scroll.isDragging || scroll.isDecelerating, !scroll.isZooming { followFinger() }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        guard let layout, let book else { return }
        // Nearly fitting means fitting: whole width, or nothing at all.
        var z = scale
        let fill = bounds.width / max(layout.size.width, 1)
        if z < 1.06 { z = 1 } else if fill > 1.06, abs(z - fill) < fill * 0.06 { z = fill }
        if z != scale { scroll.setZoomScale(z, animated: true) }
        stops = layout.stops(zoom: z, in: bounds.size, pages: book.book.pages)
        stop = nearestStop()
        settleScrolling()
        onZoom?(z)
    }
}

/// Content smaller than the screen stays put; the pager decides what a finger
/// on it means.
final class FaceScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

/// A page: its picture, or a small version of it, or paper with its number.
@MainActor
final class PageView: UIView {
    private enum State: Equatable {
        case blank
        case rough
        case sharp(Pictures.Key)
    }

    private var ref: PageRef?
    private var crop = CGRect.zero
    private var state = State.blank
    private let number = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.contentsGravity = .resize
        layer.minificationFilter = .trilinear
        isAccessibilityElement = false
        number.font = .systemFont(ofSize: 34, weight: .light)
        number.textAlignment = .center
        addSubview(number)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        number.frame = bounds
    }

    func set(ref: PageRef?, number n: Int, crop: CGRect) {
        if ref != self.ref || crop != self.crop || ref == nil {
            state = .blank
            layer.contents = nil
        }
        self.ref = ref
        self.crop = crop
        number.text = "\(n)"
        number.isHidden = state != .blank
    }

    var isSharp: Bool { if case .sharp = state { true } else { false } }

    func key(tone: Tone, sharpness: CGFloat) -> Pictures.Key? {
        guard let ref, bounds.width > 0 else { return nil }
        let scale = max(traitCollection.displayScale, 1)
        var w = bounds.width * scale * sharpness, h = bounds.height * scale * sharpness
        // Enough for any screen, and well within what a phone can hold.
        let most = 12_000_000.0
        if w * h > most {
            let k = (most / (w * h)).squareRoot()
            w *= k
            h *= k
        }
        return Pictures.Key(ref: ref, crop: crop, width: Int(w.rounded()), height: Int(h.rounded()), tone: tone)
    }

    func update(_ pictures: Pictures, tone: Tone, sharpness: CGFloat, animated: Bool, preview: () -> Picture?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.backgroundColor = tone.paper.cgColor
        number.textColor = tone.ink
        guard let key = key(tone: tone, sharpness: sharpness) else { return }
        // The same page at another size will do until the right one is drawn.
        let ready = pictures[key].map { (key, $0) }
            ?? (sharpness > 1 && !isSharp ? self.key(tone: tone, sharpness: 1).flatMap { k in pictures[k].map { (k, $0) } } : nil)
        if let (k, picture) = ready {
            guard state != .sharp(k) else { return }
            if animated, state != .blank { fade(isSharp ? 0.25 : 0.12) }
            layer.contents = picture.surface
            layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            state = .sharp(k)
            number.isHidden = true
        } else if state == .blank, let small = preview() {
            layer.contents = small.surface
            layer.contentsRect = crop
            state = .rough
            number.isHidden = true
        }
    }

    private func fade(_ seconds: Double) {
        let t = CATransition()
        t.type = .fade
        t.duration = seconds
        layer.add(t, forKey: "fade")
    }
}

/// After the newest volume. Says so, and nothing more.
final class EndView: UIView {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundColor = .ink
        label.numberOfLines = 0
        label.textAlignment = .center
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(work: String, last: String) {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineSpacing = 8
        let text = NSMutableAttributedString(string: "\(last.isEmpty ? "\(work)を読み終えました" : "\(last)まで読みました")\n", attributes: [
            .font: UIFont.text(.title3, .semibold), .foregroundColor: UIColor.words, .paragraphStyle: p,
        ])
        text.append(NSAttributedString(string: "\(last.isEmpty ? "" : "続きが届いたら、棚のいちばん上に出ます\n")もう一度めくると棚に戻ります", attributes: [
            .font: UIFont.preferredFont(forTextStyle: .subheadline), .foregroundColor: UIColor.quiet,
            .paragraphStyle: p,
        ]))
        label.attributedText = text
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 32, dy: 32)
    }
}
