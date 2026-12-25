import BookqCore
import UIKit

/// One leaf on screen: one or two pages, enlarged and moved around together.
@MainActor
final class FaceView: UIView, UIScrollViewDelegate {
    let scroll = FaceScrollView()
    private let canvas = UIView()
    /// What is drawn: the pages, or the pieces of a long one.
    private var tiles: [PageFrame] = []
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

    /// A page made for scrolling. It starts at its own width, whatever other
    /// pages are enlarged to.
    private(set) var isStrip = false
    /// Another part of a strip has come into view, or the reader has stopped.
    /// True when a finger brought it there.
    var onLook: ((Bool) -> Void)?
    /// A second screen that shows the same strip, perhaps less of it at once.
    var other: CGSize?
    /// How much of a strip can be seen at once on both, as part of its height.
    private var share: CGFloat?
    private var reach: CGFloat { share.map { min(bounds.height, $0 * scroll.contentSize.height) } ?? bounds.height }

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

    /// `depth`: how far down a strip to begin.
    func show(_ leaf: Leaf, _ session: ReadingSession, zoom: CGFloat, fromEnd: Bool = false, depth: Double? = nil) {
        guard leaf.isEnd else {
            return show(leaf, of: session[leaf.book], amongPairs: session.paired, zoom: zoom, fromEnd: fromEnd, depth: depth)
        }
        begin(leaf, nil)
        for p in pages { p.removeFromSuperview() }
        pages = []
        tiles = []
        near = []
        isStrip = false
        layout = nil
        stops = [.zero]
        scroll.setZoomScale(1, animated: false)
        scroll.contentSize = bounds.size
        scroll.isScrollEnabled = false
        scroll.pinchGestureRecognizer?.isEnabled = false
        let e = EndView(frame: bounds)
        e.show(session.ending)
        addSubview(e)
        end = e
    }

    private func begin(_ leaf: Leaf, _ b: LoadedBook?) {
        self.leaf = leaf
        book = b
        stop = nil
        end?.removeFromSuperview()
        end = nil
    }

    /// `amongPairs`: the leaves around it have two pages.
    func show(_ leaf: Leaf, of b: LoadedBook?, amongPairs: Bool = false, zoom: CGFloat = 1, fromEnd: Bool = false, depth: Double? = nil) {
        begin(leaf, b)
        guard let b else { return }
        let scale = max(traitCollection.displayScale, 1)
        let l = FaceLayout(face: leaf.face, pages: b.book.pages, cropping: b.cropping,
                           in: bounds.size, hairline: 1 / scale, amongPairs: amongPairs)
        layout = l
        aspects = leaf.face.pages.map { b.book.pages[$0].aspect }
        isStrip = b.book.pages[leaf.face.first].isStrip
        share = !isStrip ? nil : other.map {
            $0.height / max(FaceLayout(face: leaf.face, pages: b.book.pages, cropping: b.cropping, in: $0, hairline: 0).size.height, 1)
        }
        tiles = l.pages.flatMap { FaceLayout.pieces(of: $0, page: b.book.pages[$0.page], window: bounds.height) }
        near = []
        scroll.pinchGestureRecognizer?.isEnabled = true
        scroll.setZoomScale(1, animated: false)
        canvas.transform = .identity
        canvas.frame = CGRect(origin: .zero, size: l.size)
        scroll.contentSize = l.size
        while pages.count > tiles.count { pages.removeLast().removeFromSuperview() }
        while pages.count < tiles.count {
            let p = PageView()
            canvas.addSubview(p)
            pages.append(p)
        }
        for (view, f) in zip(pages, tiles) {
            // On whole pixels, so that a picture drawn at its size lands 1:1.
            let x0 = (f.frame.minX * scale).rounded() / scale, x1 = (f.frame.maxX * scale).rounded() / scale
            let y0 = (f.frame.minY * scale).rounded() / scale, y1 = (f.frame.maxY * scale).rounded() / scale
            view.frame = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            view.set(ref: b.refs[f.page], number: f.page + 1, crop: f.crop)
        }
        setZoom(zoom, fromEnd: fromEnd)
        if isStrip, let depth { scroll.contentOffset.y = clamped(depth * scroll.contentSize.height) }
        near = nearby()
    }

    func setZoom(_ asked: CGFloat, fromEnd: Bool = false) {
        guard let layout, let book else { return }
        let zoom = isStrip ? 1 : asked
        if abs(scroll.zoomScale - zoom) > 0.001 { scroll.setZoomScale(zoom, animated: false) }
        stops = layout.stops(zoom: zoom, in: CGSize(width: bounds.width, height: reach), pages: book.book.pages)
        stop = fromEnd ? stops.count - 1 : 0
        center()
        scroll.contentOffset = offset(stops[stop!])
        settleScrolling()
    }

    private func settleScrolling() {
        let c = scroll.contentSize
        scroll.isScrollEnabled = c.width > bounds.width + 0.5 || c.height > reach + 0.5
    }

    private func center() {
        let c = scroll.contentSize, scale = max(traitCollection.displayScale, 1)
        let x = (max(0, bounds.width - c.width) / 2 * scale).rounded(.down) / scale
        let y = (max(0, bounds.height - c.height) / 2 * scale).rounded(.down) / scale
        // The last lines of a strip can be brought up to where the other
        // screen shows them, too.
        let isLonger = c.height > reach + 0.5
        let inset = UIEdgeInsets(top: isLonger ? 0 : y, left: x, bottom: isLonger ? bounds.height - reach : y, right: x)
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
        guard let to = next(by), stops.indices.contains(to) else { return false }
        stop = to
        UIView.animate(springDuration: 0.32, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.scroll.contentOffset = self.offset(self.stops[to])
        }
        looked(true)
        return true
    }

    private func next(_ by: Int) -> Int? {
        guard isScrolledOnly else { return (stop ?? 0) + by }
        // A strip is mostly moved by hand: go on from what is in view. Where
        // hardly anything new would appear, take the stop after that, but
        // never leave out the last lines.
        let y = scroll.contentOffset.y, least = reach * 0.08
        if by > 0 {
            return stops.firstIndex { $0.y > y + least } ?? (stops.last!.y > y + 2 ? stops.count - 1 : nil)
        }
        return stops.lastIndex { $0.y < y - least } ?? (y > 2 ? 0 : nil)
    }

    /// Down is the only way there is.
    private var isScrolledOnly: Bool { isStrip && scroll.contentSize.width <= bounds.width + 0.5 }

    // MARK: Long strips

    /// The part of the strip above the screen; nil for other pages.
    var depth: Double? {
        isStrip && scroll.contentSize.height > 0 ? scroll.contentOffset.y / scroll.contentSize.height : nil
    }

    /// Show the part that is being read on the other screen.
    func follow(_ depth: Double) {
        guard isStrip else { return }
        UIView.animate(springDuration: 0.32, bounce: 0, options: .beginFromCurrentState) {
            self.scroll.contentOffset.y = self.clamped(depth * self.scroll.contentSize.height)
        }
        looked(false)
    }

    private func clamped(_ y: CGFloat) -> CGFloat { min(max(y, 0), max(0, scroll.contentSize.height - reach)) }

    /// A finger that lands on a strip under way only stops it.
    var isGliding: Bool { isStrip && (scroll.isDecelerating || CACurrentMediaTime() - glided < 0.05) }
    private var glided = 0.0

    /// The pieces in view, then what comes next, then what was before.
    private var near: [Int] = []

    private func nearby() -> [Int] {
        guard isStrip else { return Array(pages.indices) }
        let z = scroll.zoomScale, top = scroll.contentOffset.y / z, h = bounds.height / z
        func rank(_ f: CGRect) -> Int? {
            if f.maxY > top, f.minY < top + h { return 0 }
            if f.minY >= top + h { return f.minY < top + h * 2 ? 1 : nil }
            return f.maxY > top - h / 2 ? 2 : nil
        }
        return pages.indices.compactMap { i in rank(pages[i].frame).map { (i, $0) } }
            .sorted { ($0.1, $0.0) < ($1.1, $1.0) }.map(\.0)
    }

    private var visible: [PageView] {
        guard isStrip else { return pages }
        let z = scroll.zoomScale, top = scroll.contentOffset.y / z, h = bounds.height / z
        return pages.filter { $0.frame.maxY > top && $0.frame.minY < top + h }
    }

    private var isTelling = false
    private var isByHand = false

    /// Told afterwards: this may be in the middle of an animation block.
    private func looked(_ byHand: Bool) {
        guard isStrip else { return }
        isByHand = isByHand || byHand
        guard !isTelling else { return }
        isTelling = true
        Task {
            let byHand = isByHand
            isTelling = false
            isByHand = false
            near = nearby()
            onLook?(byHand)
        }
    }

    /// Follow a reader who moves the page by hand: on to the next stop when it
    /// comes near, so that a tap goes on from what has been read. Two halves
    /// of a spread can share a place on screen; the order tells them apart.
    private func followFinger() {
        guard stops.count > 1, !isScrolledOnly else { return }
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
        near.compactMap { pages[$0].key(tone: tone, sharpness: isStrip ? scroll.zoomScale : sharpness) }
    }

    func update(_ pictures: Pictures, _ previews: Previews, tone: Tone, sharpness: CGFloat, animated: Bool) {
        guard let book, !leaf!.isEnd else { return }
        let near = Set(near)
        for (i, (view, f)) in zip(pages, tiles).enumerated() {
            // The rest of a strip makes do with little.
            if !near.contains(i) { view.rest() }
            view.update(near.contains(i) ? pictures : nil, tone: tone, sharpness: isStrip ? scroll.zoomScale : sharpness,
                        animated: animated) {
                previews.image(book, f.page, tone: tone)
            }
        }
    }

    /// Every page is there at full quality.
    var isSharp: Bool { end != nil || (!pages.isEmpty && visible.allSatisfy(\.isSharp)) }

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
        if isStrip, nearby() != near { looked(scroll.isTracking || scroll.isDecelerating) }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
        if !willDecelerate { looked(true) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        glided = CACurrentMediaTime()
        looked(true)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        guard let layout, let book else { return }
        // Nearly fitting means fitting: whole width, or nothing at all.
        var z = scale
        let fill = bounds.width / max(layout.size.width, 1)
        if z < 1.06 { z = 1 } else if fill > 1.06, abs(z - fill) < fill * 0.06 { z = fill }
        if z != scale { scroll.setZoomScale(z, animated: true) }
        stops = layout.stops(zoom: z, in: CGSize(width: bounds.width, height: reach), pages: book.book.pages)
        stop = nearestStop()
        settleScrolling()
        isStrip ? looked(true) : onZoom?(z)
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
        /// Damaged in the library.
        case lost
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
        number.numberOfLines = 0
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
        self.n = n
        if state == .blank { number.text = "\(n)" }
        number.isHidden = layer.contents != nil
    }
    private var n = 0

    /// As good as it gets.
    var isSharp: Bool {
        switch state {
        case .sharp, .lost: true
        default: false
        }
    }

    /// Out of view: give the picture back.
    func rest() {
        guard case .sharp = state else { return }
        state = .blank
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = nil
        CATransaction.commit()
        number.text = "\(n)"
        number.isHidden = false
    }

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

    /// Without `pictures`: a small one will do.
    func update(_ pictures: Pictures?, tone: Tone, sharpness: CGFloat, animated: Bool, preview: () -> Picture?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.backgroundColor = tone.paper.cgColor
        number.textColor = tone.ink
        guard let key = key(tone: tone, sharpness: sharpness) else { return }
        // The same page at another size will do until the right one is drawn.
        let ready = pictures?[key].map { (key, $0) }
            ?? (sharpness > 1 && !isSharp ? self.key(tone: tone, sharpness: 1).flatMap { k in pictures?[k].map { (k, $0) } } : nil)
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
        if !isSharp, pictures?.isLost(key.ref) == true {
            state = .lost
            let text = NSMutableAttributedString(string: "\(n)\n", attributes: [.font: number.font!])
            text.append(NSAttributedString(string: "このページは開けません", attributes: [.font: UIFont.text(.subheadline)]))
            number.attributedText = text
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

    func show(_ words: (title: String, note: String)) {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineSpacing = 8
        let text = NSMutableAttributedString(string: words.title + "\n", attributes: [
            .font: UIFont.text(.title3, .semibold), .foregroundColor: UIColor.words, .paragraphStyle: p,
        ])
        text.append(NSAttributedString(string: words.note, attributes: [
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
