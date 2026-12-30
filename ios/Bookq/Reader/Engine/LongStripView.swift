import BookqCore
import UIKit

/// What a finger does to a long strip.
@MainActor
protocol LongStripViewDelegate: AnyObject {
    /// The page moved under a finger, or glides on after one.
    func longStripMoved(_ view: LongStripView)
    /// It lies still again.
    func longStripRested(_ view: LongStripView)
    /// The last finger is just lifting: a drag that UIKit reports now has
    /// none behind it.
    var isFingerLifting: Bool { get }
}

/// A long strip (`LongStrip`): the page at a readable width, centred, in a
/// scroll view that only goes up and down — so a sideways swipe still belongs
/// to the pager around it.
///
/// The picture is made of pieces, and only those around the screen exist.
/// Where one is not there yet, its part of the page's preview shows
/// (`PreviewStore`).
/// They fail as the one page they are (`PageImageView`): it is asked for once
/// more for all of them, and one of them has the words and the button.
/// Another paper is put on one of them after the other, and each shows the
/// old one until then: all at once would be the page in memory twice.
/// Without its margins, or with them again, the page is cut into other
/// pieces: what was on screen stays there until the new ones that belong there
/// have come (`LongStripRemains`), and only then those around the screen do.
@MainActor
final class LongStripView: UIView {
    struct Content {
        var page: Int
        var layout: LongStrip
        /// Distance from the page's top to the screen's.
        var offset: CGFloat
        var url: URL
        /// Pixels across, for the decoder.
        var pieceWidth: Int
        /// The paper it is on.
        var tone = Tone.white

        func request(forPiece index: Int) -> ImageRequest {
            ImageRequest(url: url, target: .piece(
                .init(index: index, count: layout.pieceCount, crop: layout.crop),
                width: pieceWidth), tone: tone)
        }
    }

    /// How long a step takes.
    nonisolated static let stepDuration: TimeInterval = 0.32
    /// A finger that lands on a gliding page has stopped it before its tap is
    /// judged; for this long it still counts as gliding.
    nonisolated static let glideGrace: CFTimeInterval = 0.05

    weak var delegate: (any LongStripViewDelegate)?
    let scrollView = UIScrollView()
    private let picture = UIView()
    let remains = LongStripRemains()
    private(set) var content: Content?
    /// The pieces that exist, by index.
    private(set) var pieces: [Int: PageImageView] = [:]
    private var spare: [PageImageView] = []
    private var pipeline: ImagePipeline = .shared
    private var onAspectRatio: ((CGFloat) -> Void)?
    /// The page's preview, when one is ready.
    var preview: (() -> UIImage?)?
    private var shownPreview: UIImage?
    /// The paper it is on.
    private var previewTone = Tone.white
    /// `isAwaitingPage` changed.
    var onLoading: (() -> Void)?
    private var toldAwaiting = false
    /// `failureNote` changed.
    var onFailureChange: (() -> Void)?
    /// The page's number inside its chapter, counted from 1.
    var pageNumber: Int? {
        didSet { for piece in pieces.values { piece.pageNumber = pageNumber } }
    }
    private var laidOutSize: CGSize = .zero
    /// The pieces `updatePieces` last settled on.
    private var held: (wanted: Range<Int>, seen: Range<Int>)?
    private var isUpdatingPieces = false
    /// The piece that asks for the page again. The other failed ones wait for
    /// it, or each would send a request of its own.
    private var asking: Int?
    private var askedAgain = false
    /// How the page had failed when it was cut anew: it is not asked for again
    /// for that.
    private var inherited: PageFailure?
    /// The piece that another paper is being put on.
    private var reprinting: PageImageView?
    private var toldFailure: String?
    /// The app moves the page itself: not a finger's doing.
    private var isPlacing = false
    /// Where a running step set out from.
    private var stepOrigin: CGFloat?
    private var stepCount = 0
    private var glidedAt: CFTimeInterval = 0
    /// A finger has stopped the glide that the last release began.
    private var isStopped = false
    /// A tap has counted since the last finger landed.
    private var isTapped = false
    /// The finger has moved the page further than a tap may, or flung it.
    private(set) var isDrag = false
    private var isTaking = false
    private var dragStart: CGFloat = 0

    /// Whether the page is gliding on after a finger let go. Replaceable for
    /// tests, which cannot fling it.
    lazy var isGliding: () -> Bool = { [weak self] in
        guard let self else { return false }
        return scrollView.isDecelerating || CACurrentMediaTime() - glidedAt < Self.glideGrace
    }

    /// A finger lands. Whether it stops the page on its way: only the first
    /// one can. UIKit goes on calling the page decelerating until after that
    /// one has lifted, and a thumb that lands beside or after it is there to
    /// tap.
    func fingerLands() -> Bool {
        isTapped = false
        isDrag = false
        guard !isStopped, isGliding() else { return false }
        isStopped = true
        return true
    }

    /// A finger that lifts has tapped, though it may have slipped a little:
    /// the page does not go on with what is left of its speed.
    func tapped() { isTapped = true }

    /// Drawn at the high priority of the page being read: with the pieces it
    /// is about to need, not just those on screen.
    private var priority: ImagePriority = .normal
    private var isBeingRead: Bool { priority == .high }

    var frameColor = UIColor(white: 0.12, alpha: 1) {
        didSet { for piece in pieces.values { piece.frameColor = frameColor } }
    }
    /// Off on a screen nobody can touch.
    var offersRetry = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.scrollsToTop = false
        scrollView.backgroundColor = .clear
        // Two fingers are a pinch to the page list, never a scroll.
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 1
        addSubview(scrollView)
        scrollView.addSubview(picture)
        scrollView.addSubview(remains)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("LongStripView is created in code only")
    }

    // MARK: - Content

    /// Shows `new`. The page is moved only when its layout or its place
    /// changed, and never away from under a finger.
    func configure(_ new: Content, pipeline: ImagePipeline, priority: ImagePriority,
                   onAspectRatio: @escaping (CGFloat) -> Void) {
        let old = content
        if let old, old.url != new.url || old.layout.pieceCount != new.layout.pieceCount
            || old.layout.crop != new.layout.crop {
            if old.url == new.url, old.layout.crop != new.layout.crop {
                leaveRemains(of: old.layout)
            } else {
                remains.clear()
            }
            dropPieces()
            if old.url != new.url {
                askedAgain = false
                showPreview(nil)
            }
        }
        content = new
        previewArrived()
        self.pipeline = pipeline
        self.priority = priority
        self.onAspectRatio = onAspectRatio
        guard bounds.width > 0, bounds.height > 0 else { return }
        defer { inherited = nil }
        if old == nil || !old!.layout.isDrawn(like: new.layout) || laidOutSize != bounds.size {
            layOut()
        } else {
            place(at: new.offset)
            held = nil
            updatePieces()
        }
    }

    /// The page is about to be cut into other pieces.
    private func leaveRemains(of layout: LongStrip) {
        let seen = layout.piecesSeen(at: offset)
        if !seen.isEmpty, seen.allSatisfy({ pieces[$0]?.isShowingFailure == true }) {
            inherited = pieces[seen.lowerBound]?.failure
        }
        // Cut twice in a row: what is there from the first time stays until
        // the screen is full again.
        guard remains.isEmpty else { return }
        remains.take(pieces.filter { seen.contains($0.key) && $0.value.showsOwnImage }
            .compactMapValues(\.displayedImage), of: layout)
    }

    func setPriority(_ priority: ImagePriority) {
        guard priority != self.priority else { return }
        self.priority = priority
        held = nil
        updatePieces()
    }

    func prepareForReuse() {
        onFailureChange = nil
        onLoading = nil
        toldAwaiting = false
        remains.clear()
        dropPieces()
        stopMoving()
        content = nil
        preview = nil
        showPreview(nil)
        askedAgain = false
        pageNumber = nil
        onAspectRatio = nil
        delegate = nil
        laidOutSize = .zero
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if laidOutSize != bounds.size { layOut() }
    }

    private func layOut() {
        guard let content, bounds.width > 0, bounds.height > 0 else { return }
        let layout = content.layout
        laidOutSize = bounds.size
        stopMoving()
        isPlacing = true
        scrollView.frame = bounds
        scrollView.contentSize = CGSize(width: bounds.width, height: layout.height)
        let left = align((bounds.width - layout.width) / 2)
        picture.frame = CGRect(x: left, y: 0, width: align(left + layout.width) - left,
                               height: layout.height)
        // The last step of a screen that shows more than the other one leaves
        // room below the page; a page that fits is centred.
        let short = max(layout.window - layout.height, 0)
        scrollView.contentInset = UIEdgeInsets(
            top: align(short / 2), left: 0,
            bottom: max(bounds.height - layout.window, 0), right: 0)
        scrollView.isScrollEnabled = layout.maxOffset > 0
        isPlacing = false
        for (index, piece) in pieces {
            piece.frame = frame(ofPiece: index)
            piece.backdrop = backdrop(ofPiece: index)
        }
        remains.lay(in: picture.frame, showing: layout.crop)
        held = nil
        place(at: content.offset)
        updatePieces()
    }

    private func align(_ value: CGFloat) -> CGFloat {
        let scale = max(traitCollection.displayScale, 1)
        return (value * scale).rounded() / scale
    }

    // MARK: - Moving

    /// Distance from the page's top to the screen's, as the finger left it.
    var offset: CGFloat { scrollView.contentOffset.y }

    /// The page is under way: a finger has it, or it glides. Not one that a
    /// finger only touches (`isTracking`): so it is while a tap is judged,
    /// and the step it asks for would be lost.
    var isMoving: Bool { scrollView.isDragging || scrollView.isDecelerating }

    /// It slides to where a step ends.
    var isStepping: Bool { stepOrigin != nil }

    /// The finger on it has moved the page further than a tap may.
    var isDraggedPastTap: Bool {
        scrollView.isDragging && !scrollView.isDecelerating
            && abs(offset - dragStart) > ReaderPagerController.tapSlop
    }

    /// A step, or a place given from outside. Whether the page had to be taken
    /// from a finger or a glide: the delegate is not told that it lies still.
    @discardableResult
    func scroll(to offset: CGFloat, animated: Bool) -> Bool {
        let isTaken = takeFromFinger()
        // Counted from here, should a finger still be there.
        defer { (isDrag, dragStart) = (false, self.offset) }
        guard animated, window != nil else {
            stopMoving()
            content?.offset = offset
            show(offset)
            updatePieces()
            return isTaken
        }
        // Steps made in one go: nothing of the first was drawn yet, and the
        // page is still seen where that one set out.
        let shown = shownOffset
        if stepOrigin == nil || abs(shown - self.offset) > 0.5 { stepOrigin = shown }
        stepCount += 1
        let count = stepCount
        content?.offset = offset
        isPlacing = true
        UIView.animate(springDuration: Self.stepDuration, bounce: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.scrollView.contentOffset.y = self.align(offset)
        } completion: { [weak self] _ in
            guard let self else { return }
            if count == self.stepCount {
                self.stepOrigin = nil
                self.held = nil
                self.updatePieces()
            }
            // Also when it was cut short. Not from in here: what did that may
            // be a layout that is still being made.
            Task {
                guard !self.isStepping, !self.isMoving else { return }
                self.delegate?.longStripRested(self)
            }
        }
        isPlacing = false
        // Only now does `offset` say where the step goes: what it brings on
        // screen has to be there before it arrives.
        updatePieces()
        return isTaken
    }

    /// Ends a drag or a glide; whether there was one. A finger that holds the
    /// page while another one taps loses it: UIKit would put the page back
    /// where that finger has it. One that is just lifting lets go by itself.
    private func takeFromFinger() -> Bool {
        let isHeld = scrollView.isDragging && scrollView.isTracking
            && delegate?.isFingerLifting != true
        guard isHeld || scrollView.isDecelerating else { return false }
        isTaking = true
        defer { isTaking = false }
        if isHeld {
            scrollView.panGestureRecognizer.isEnabled = false
            scrollView.panGestureRecognizer.isEnabled = true
        }
        if scrollView.isDecelerating {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        }
        return true
    }

    /// Puts the page where it belongs, unless a step is on its way there.
    func settle(at offset: CGFloat) {
        place(at: offset)
        updatePieces()
    }

    /// Where the page is seen right now, in the middle of a step too.
    private var shownOffset: CGFloat {
        guard stepOrigin != nil, let layer = scrollView.layer.presentation() else { return offset }
        return layer.bounds.origin.y
    }

    private func place(at offset: CGFloat) {
        content?.offset = offset
        if !isMoving { show(offset) }
    }

    private func show(_ offset: CGFloat) {
        let y = align(offset) - scrollView.contentInset.top
        guard abs(scrollView.contentOffset.y - y) > 0.5 else { return }
        isPlacing = true
        scrollView.contentOffset = CGPoint(x: 0, y: y)
        isPlacing = false
    }

    private func stopMoving() {
        stepCount += 1
        stepOrigin = nil
        // The end of the step would have gone on with the paper.
        held = nil
        scrollView.layer.removeAllAnimations()
        guard scrollView.isDecelerating else { return }
        isPlacing = true
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        isPlacing = false
    }

    // MARK: - Pieces

    private func frame(ofPiece index: Int) -> CGRect {
        guard let layout = content?.layout else { return .zero }
        let height = layout.height / CGFloat(layout.pieceCount)
        let top = align(CGFloat(index) * height)
        return CGRect(x: 0, y: top, width: picture.bounds.width,
                      height: align(CGFloat(index + 1) * height) - top)
    }

    /// Pieces around the screen come, the others go. During a step only what
    /// slides past is loaded, so that both ends of it fit the limit.
    private func updatePieces() {
        guard let content, laidOutSize != .zero, !isUpdatingPieces else { return }
        isUpdatingPieces = true
        defer {
            isUpdatingPieces = false
            piecesChanged()
        }
        let layout = content.layout
        let y = offset
        let seen = layout.piecesSeen(at: y)
        let wanted: Range<Int>
        if let stepOrigin {
            wanted = layout.pieces(slidingFrom: stepOrigin, to: y) { pieces[$0] != nil }
        } else {
            // The remains take the room of the pieces out of sight.
            wanted = isBeingRead && remains.isEmpty ? layout.piecesKept(at: y) : seen
        }
        if !remains.isEmpty, remains.height + layout.height / CGFloat(layout.pieceCount)
            * CGFloat(wanted.count) > 5 * layout.screenHeight {
            remains.clear()
        }
        if let held, held == (wanted, seen) { return }
        held = (wanted, seen)
        var changed = false
        // What slides past may take all the room there is.
        if stepOrigin != nil, let piece = reprinting {
            piece.stopLoading()
            reprinting = nil
        }
        for (index, piece) in pieces where !wanted.contains(index) {
            retire(piece)
            pieces[index] = nil
            changed = true
        }
        if let asking, pieces[asking] == nil { callOffAsking() }
        UIView.performWithoutAnimation {
            // On screen first, then what comes next, then what was before.
            let order = seen.clamped(to: wanted) + wanted.filter { $0 >= seen.upperBound }
                + wanted.filter { $0 < seen.lowerBound }
            for index in order {
                let piece: PageImageView
                if let existing = pieces[index] {
                    piece = existing
                } else {
                    piece = spare.popLast() ?? PageImageView()
                    piece.frame = frame(ofPiece: index)
                    piece.frameColor = frameColor
                    piece.offersRetry = offersRetry
                    piece.pageNumber = pageNumber
                    piece.asksAgain = false
                    piece.tellsFailure = false
                    piece.backdrop = backdrop(ofPiece: index)
                    piece.onRetry = { [weak self] in self?.retry() }
                    piece.isCovered = { [weak self] in self?.remains.isEmpty == false }
                    piece.onAspectRatio = { [weak self] in self?.onAspectRatio?($0) }
                    piece.onLoading = { [weak self] in self?.piecesChanged() }
                    piece.onFailureChange = { [weak self] in self?.piecesChanged() }
                    picture.addSubview(piece)
                    pieces[index] = piece
                    changed = true
                }
                if let asking, asking != index {
                    if !piece.showsOwnImage {
                        piece.setRequest(nil, pipeline: pipeline, priority: .normal)
                    }
                    continue
                }
                let request = content.request(forPiece: index)
                if piece !== reprinting, isOutdated(piece) {
                    guard reprinting == nil, stepOrigin == nil else { continue }
                    reprinting = piece
                    // Called off by a step, it has the request already.
                    if piece.request == request { piece.load() }
                }
                // The one that asks again does so for the page on screen,
                // which nothing else may be waiting for then.
                let isWaitedFor = seen.contains(index) || index == asking
                piece.setRequest(request, pipeline: pipeline,
                                 priority: isBeingRead && isWaitedFor ? .high : .normal,
                                 failure: inherited)
            }
        }
        if changed, isBeingRead {
            pipeline.keepPieces(wanted, of: layout.pieceCount, width: content.pieceWidth,
                                crop: layout.crop, on: content.tone, for: content.url)
        }
    }

    /// It still shows the paper before, and may be printed on the new one.
    private func isOutdated(_ piece: PageImageView) -> Bool {
        guard let tone = content?.tone, let shown = piece.shownTone, shown != tone else { return false }
        return !piece.failed || piece.request?.tone != tone
    }

    private func dropPieces() {
        held = nil
        reprinting = nil
        callOffAsking()
        for piece in pieces.values { retire(piece) }
        pieces = [:]
    }

    private func retire(_ piece: PageImageView) {
        if piece === reprinting { reprinting = nil }
        piece.prepareForReuse()
        piece.backdrop = nil
        piece.removeFromSuperview()
        if spare.count < 3 { spare.append(piece) }
    }

    // MARK: - State of the pictures

    private var piecesOnScreen: [PageImageView] {
        guard let content else { return [] }
        return content.layout.piecesSeen(at: offset).compactMap { pieces[$0] }
    }

    var showsPicture: Bool {
        let seen = piecesOnScreen
        return !seen.isEmpty && seen.allSatisfy(\.showsOwnImage)
    }

    /// Some of what is on screen is still being loaded, or waits for the
    /// piece that asks for the page again. Not for any other piece that is
    /// out of sight: that one may be held back itself until this ends
    /// (`ImagePipeline.holdOtherPages`).
    var isAwaitingPage: Bool {
        guard content != nil else { return false }
        let seen = piecesOnScreen
        return seen.isEmpty || seen.contains(where: \.isAwaitingPage)
            || asking != nil && !showsPicture
    }

    /// Gives up on the page, also on asking for it again; what is shown
    /// stays.
    func stopLoading() {
        for piece in pieces.values { piece.stopLoading() }
        reprinting = nil
        asking = nil
        askedAgain = true
    }

    // MARK: - Preview

    /// Where a piece is not there yet, that is.
    var showsPreview: Bool { shownPreview != nil }

    /// Previews became ready. One that is up stays, unless it is on the paper
    /// before.
    func previewArrived() {
        guard !showsPreview || previewTone != content?.tone, let image = preview?() else { return }
        showPreview(image)
    }

    private func showPreview(_ image: UIImage?) {
        shownPreview = image
        previewTone = content?.tone ?? .white
        for (index, piece) in pieces { piece.backdrop = backdrop(ofPiece: index) }
    }

    /// Each piece has its own part of the preview, and drops it when it is
    /// there itself: seen through a page with clear places, the preview would
    /// blur its lines.
    private func backdrop(ofPiece index: Int) -> PageImageView.Backdrop? {
        // The preview shows all of the page, the pieces what is left of it.
        let crop = content?.layout.crop ?? .whole
        let page = crop.place(of: .whole, in: picture.bounds)
        guard let shownPreview, PageImageView.isPreview(shownPreview.size, shapedLike: page.size)
        else { return nil }
        let frame = frame(ofPiece: index)
        return .init(image: shownPreview, part: CGRect(
            x: crop.x, y: (frame.minY - page.minY) / page.height,
            width: crop.width, height: frame.height / page.height))
    }

    // MARK: - A page that does not load

    /// What the page says in its place, for VoiceOver.
    var failureNote: String? {
        pieces.values.first { $0.tellsFailure && $0.isShowingFailure }?.failureNote
    }

    /// 再読み込み: the user asks for the page again. False when nothing of it
    /// has failed.
    @discardableResult
    func retry() -> Bool {
        guard let content, let failed = failedPiece(in: 0..<content.layout.pieceCount)
        else { return false }
        pipeline.forgetUndecodable(content.url)
        askedAgain = false
        ask(with: failed)
        return true
    }

    /// Of these pieces, the failed one nearest to the middle of the screen.
    private func failedPiece(in range: Range<Int>) -> Int? {
        let middle = middleOfScreen
        func distance(_ index: Int) -> CGFloat {
            let frame = frame(ofPiece: index)
            return max(frame.minY - middle, middle - frame.maxY, 0)
        }
        return range.filter { pieces[$0]?.isShowingFailure == true }
            .min { distance($0) < distance($1) }
    }

    private var middleOfScreen: CGFloat { offset + bounds.height / 2 }

    /// Some piece loaded, failed, came or went, or the page was moved.
    private func piecesChanged() {
        guard !isUpdatingPieces else { return }
        if let piece = reprinting, !piece.isLoading {
            // The next one, or all that is wanted once this was the last.
            reprinting = nil
            held = nil
            updatePieces()
            return
        }
        if !remains.isEmpty, !isAwaitingPage, !isStepping {
            // All that belongs on screen has come, or has failed.
            remains.clear()
            held = nil
            updatePieces()
            return
        }
        defer {
            if toldAwaiting != isAwaitingPage {
                toldAwaiting.toggle()
                onLoading?()
            }
        }
        if asking == nil, !piecesOnScreen.contains(where: \.isAwaitingPage), asksAgain() {
            // The answer comes back here.
        } else if !pieces.values.contains(where: \.isAwaitingPage) {
            piecesEnded()
        } else if toldFailure != nil {
            // The words follow the screen while other pieces are on their way.
            tellFailure()
        }
        let note = failureNote
        guard note != toldFailure else { return }
        toldFailure = note
        onFailureChange?()
    }

    /// The page cannot be opened, and has not been asked for again yet. Not
    /// left until every piece has ended: other pages would go out before it.
    private func asksAgain() -> Bool {
        guard offersRetry, !askedAgain, let content,
              let failed = failedPiece(in: 0..<content.layout.pieceCount),
              pieces[failed]?.failure == .unreadable, pipeline.allowsSecondAsk(for: content.url)
        else { return false }
        askedAgain = true
        ask(with: failed)
        return true
    }

    /// No piece is on its way any more.
    private func piecesEnded() {
        if asking != nil {
            // Answered. The others find the bytes on this device, or that
            // the server is not asked any more.
            asking = nil
            held = nil
            updatePieces()
        } else {
            tellFailure()
        }
    }

    /// While what is on screen is there, nothing has failed yet for the
    /// reader. Nor while the middle of the screen is still loading: the rest
    /// of a failed piece at the edge has no room for the words.
    private func tellFailure() {
        guard let content else { return }
        let seen = content.layout.piecesSeen(at: offset)
        let middle = middleOfScreen
        let isMiddleLoading = seen.contains {
            let frame = frame(ofPiece: $0)
            return frame.minY <= middle && middle < frame.maxY && pieces[$0]?.isAwaitingPage == true
        }
        let telling = isMiddleLoading ? nil : failedPiece(in: seen)
        for (index, piece) in pieces {
            if index == telling {
                piece.failureCenterY = middleOfScreen - frame(ofPiece: index).minY
            }
            piece.tellsFailure = index == telling
        }
    }

    private func ask(with index: Int) {
        asking = index
        isUpdatingPieces = true
        pieces[index]?.load()
        isUpdatingPieces = false
        held = nil
        updatePieces()
    }

    /// The asking piece was scrolled away before the answer came.
    private func callOffAsking() {
        guard asking != nil else { return }
        asking = nil
        askedAgain = false
    }
}

extension LongStripView: UIScrollViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // A finger that slipped a little as it tapped, or that rested beside
        // the one that did, is told of only here, as it lifts: the step has
        // set out by now and goes on.
        guard delegate?.isFingerLifting != true else {
            dragStart = offset
            return
        }
        // Taken over in the middle of a step: go on from what is seen.
        let shown = shownOffset
        if stepOrigin != nil {
            stopMoving()
            isPlacing = true
            scrollView.contentOffset.y = shown
            isPlacing = false
        }
        dragStart = shown
        isDrag = false
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isPlacing, !isTaking else { return }
        if scrollView.isDecelerating { glidedAt = CACurrentMediaTime() }
        // What UIKit still adds as a tap lifts is no drag.
        if scrollView.isDragging, abs(offset - dragStart) > ReaderPagerController.tapSlop,
           !(isTapped && delegate?.isFingerLifting == true) {
            isDrag = true
        }
        updatePieces()
        if isMoving { delegate?.longStripMoved(self) }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if isTapped, !isDrag {
            targetContentOffset.pointee.y = offset
        } else {
            isDrag = true
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard !isTaking else { return }
        if decelerate { isStopped = false } else { delegate?.longStripRested(self) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if !isTaking { delegate?.longStripRested(self) }
    }
}

private extension LongStrip {
    /// Only the steps differ.
    func isDrawn(like other: LongStrip) -> Bool {
        width == other.width && height == other.height
            && screenHeight == other.screenHeight && window == other.window && crop == other.crop
    }
}
