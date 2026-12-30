import BookqCore
import UIKit

/// One slot of the paging strip: 1–2 pages, lying to each other as the
/// session says (`ReaderSession.placement`), centred. In right-to-left books
/// the spread's first page sits on the right, as on paper.
///
/// The slot is wider than the visible page area by `horizontalInset` on
/// each side — the gutter between neighbouring spreads while swiping, or
/// the 5 pt half-gap of the landscape peek strip — so the page box is the
/// slot minus the insets.
@MainActor
final class SpreadView: UIView {
    struct Content {
        var spread: Int
        var pages: [Int]
        var aspectRatios: [CGFloat]
        var placement: SpreadPlacement?
        var requests: [ImageRequest?]
        /// Page numbers inside the chapter, for a page that does not load.
        var pageNumbers: [Int] = []
        /// The spread is one long strip: this is shown instead of the page.
        var strip: LongStripView.Content?
    }

    struct Style: Equatable {
        var horizontalInset: CGFloat
        var frameColor: UIColor
        var displayScale: CGFloat
    }

    /// A page has another bitmap on screen.
    var onDisplay: ((_ page: Int) -> Void)?

    private(set) var spreadIndex = -1
    private(set) var pages: [Int] = []
    private var aspectRatios: [CGFloat] = []
    private var placement: SpreadPlacement?
    private var style = Style(horizontalInset: 0, frameColor: UIColor(white: 0.12, alpha: 1),
                              displayScale: 1)
    private var pageViews: [PageImageView] = []
    /// Made already, for a spread of more pages than this one.
    private var sparePageViews: [PageImageView] = []
    /// Every one there is, in use or not.
    var allPageViews: [PageImageView] { pageViews + sparePageViews }
    private(set) var stripView: LongStripView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
    }

    /// Has the views at hand that `configure` needs for `pages`.
    func makeReady(forPages pages: Int) {
        while allPageViews.count < pages { sparePageViews.append(PageImageView()) }
    }

    /// Show `content`. Re-configuring the same spread keeps the page views
    /// (and their bitmaps) and only updates what changed. `onLoading`: a page
    /// began or ended loading.
    func configure(_ content: Content, style: Style, pipeline: ImagePipeline,
                   priority: ImagePriority,
                   preview: @escaping (_ page: Int) -> UIImage? = { _ in nil },
                   onLoading: @escaping () -> Void = {},
                   onFailureChange: @escaping () -> Void = {},
                   onAspectRatio: @escaping (_ page: Int, _ ratio: CGFloat,
                                             _ laidOut: CGFloat?) -> Void) {
        if content.spread != spreadIndex || content.pages != pages {
            for view in pageViews { view.prepareForReuse() }
            stripView?.prepareForReuse()
        }
        spreadIndex = content.spread
        pages = content.pages
        aspectRatios = content.aspectRatios
        placement = content.placement
        self.style = style
        let shown = content.strip == nil ? pages.count : 0
        while pageViews.count < shown {
            let view = sparePageViews.popLast() ?? PageImageView()
            pageViews.append(view)
            addSubview(view)
        }
        while pageViews.count > shown {
            let view = pageViews.removeLast()
            view.prepareForReuse()
            view.removeFromSuperview()
            sparePageViews.append(view)
        }
        for (i, view) in pageViews.enumerated() {
            let page = pages[i]
            view.frameColor = style.frameColor
            // Report the ratio this cell is laid out with *now* (read at
            // callback time): the session compares the decode against it,
            // not against the store the decode itself just updated.
            view.onAspectRatio = { [weak self] ratio in
                onAspectRatio(page, ratio, self?.aspectRatios[safe: i])
            }
            view.onDisplay = { [weak self] in self?.onDisplay?(page) }
            view.preview = { preview(page) }
            view.onLoading = onLoading
            view.pageNumber = content.pageNumbers[safe: i]
            view.onFailureChange = onFailureChange
            view.setRequest(content.requests[safe: i] ?? nil, pipeline: pipeline,
                            priority: priority)
        }
        configureStrip(content, pipeline: pipeline, priority: priority,
                       preview: preview, onLoading: onLoading,
                       onFailureChange: onFailureChange) { [weak self] ratio in
            guard let self, let page = self.pages.first else { return }
            onAspectRatio(page, ratio, self.aspectRatios.first)
        }
        setNeedsLayout()
    }

    private func configureStrip(_ content: Content, pipeline: ImagePipeline,
                                priority: ImagePriority,
                                preview: @escaping (Int) -> UIImage?,
                                onLoading: @escaping () -> Void,
                                onFailureChange: @escaping () -> Void,
                                onAspectRatio: @escaping (CGFloat) -> Void) {
        guard let strip = content.strip else {
            stripView?.prepareForReuse()
            stripView?.removeFromSuperview()
            stripView = nil
            return
        }
        let view = stripView ?? LongStripView()
        if stripView == nil {
            stripView = view
            addSubview(view)
        }
        view.frame = bounds.insetBy(dx: style.horizontalInset, dy: 0)
        view.frameColor = style.frameColor
        view.pageNumber = content.pageNumbers.first
        view.preview = { preview(strip.page) }
        view.onLoading = onLoading
        view.onFailureChange = onFailureChange
        view.configure(strip, pipeline: pipeline, priority: priority,
                       onAspectRatio: onAspectRatio)
    }

    func setFrameColor(_ color: UIColor) {
        style.frameColor = color
        for view in pageViews { view.frameColor = color }
        stripView?.frameColor = color
    }

    func setPriority(_ priority: ImagePriority) {
        for view in pageViews { view.setPriority(priority) }
        stripView?.setPriority(priority)
    }

    func setResolutionFactor(_ factor: CGFloat) {
        for view in pageViews { view.setResolutionFactor(factor) }
    }

    /// Every page has its own bitmap up (the perf monitor's "shown") — a
    /// placeholder thumbnail does not count, or a jump would be timed to
    /// the thumbnail instead of the page.
    var showsAllPages: Bool {
        if let stripView { return stripView.showsPicture }
        return !pageViews.isEmpty && pageViews.allSatisfy { $0.showsOwnImage }
    }

    /// Some page is still being loaded.
    var isAwaitingPages: Bool {
        stripView?.isAwaitingPage ?? pageViews.contains { $0.isAwaitingPage }
    }

    /// Previews became ready (`PageImageView.previewArrived`).
    func previewsArrived() {
        for view in pageViews { view.previewArrived() }
        stripView?.previewArrived()
    }

    func stopLoading() {
        for view in pageViews { view.stopLoading() }
        stripView?.stopLoading()
    }

    /// What is on screen of `page`, if this spread has it.
    func picture(ofPage page: Int, in frame: CGSize) -> CurlPicture? {
        pages.firstIndex(of: page).flatMap { pageViews[safe: $0]?.picture(in: frame) }
    }

    /// `page` has failed, and nothing is on screen of it.
    func isEmptied(ofPage page: Int) -> Bool {
        guard let i = pages.firstIndex(of: page), let view = pageViews[safe: i] else { return false }
        return view.isShowingFailure && view.displayedImage == nil
    }

    func finishFades() {
        for view in pageViews { view.finishFade() }
    }

    /// Some page lies at least partly inside `rect` of `view` — on screen
    /// when `rect` is the viewport (the perf monitor's "visible").
    func hasPage(inside rect: CGRect, of view: UIView) -> Bool {
        (pageViews + [stripView].compactMap { $0 }).contains { page in
            let overlap = page.convert(page.bounds, to: view).intersection(rect)
            return !overlap.isNull && overlap.width >= 1 && overlap.height >= 1
        }
    }

    /// What the pages of this spread that did not load say, in page order.
    var failureNotes: [String] {
        pageViews.compactMap(\.failureNote) + [stripView?.failureNote].compactMap { $0 }
    }

    func tellsFailure(ofPage page: Int) -> Bool {
        guard let i = pages.firstIndex(of: page) else { return false }
        return pageViews[safe: i]?.isShowingFailure ?? (stripView?.failureNote != nil)
    }

    /// Re-request every failed page (VoiceOver's 再読み込み action).
    func retryFailedPages() -> Bool {
        var any = stripView?.retry() ?? false
        for view in pageViews where view.failed {
            view.retry()
            any = true
        }
        return any
    }

    func prepareForReuse() {
        for view in pageViews { view.prepareForReuse() }
        onDisplay = nil
        stripView?.prepareForReuse()
        spreadIndex = -1
        pages = []
        aspectRatios = []
        placement = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = bounds.insetBy(dx: style.horizontalInset, dy: 0)
        stripView?.frame = box
        guard let placement, placement.pages.count == pageViews.count else { return }
        // The box, not this view, begins on a whole pixel of the screen.
        let frames = Self.frames(of: placement, in: box, scale: style.displayScale)
        for (view, frame) in zip(pageViews, frames) { view.frame = frame }
    }

    /// The pages of a spread in the middle of `box`. The paper that turns
    /// (`PageCurl`) has them there, too, or a page would move as the one
    /// takes over from the other.
    static func frames(of placement: SpreadPlacement, in box: CGRect, scale: CGFloat) -> [CGRect] {
        let x = box.minX + margin(beside: placement.size.width, in: box.width, scale: scale)
        let y = box.minY + margin(beside: placement.size.height, in: box.height, scale: scale)
        return placement.pages.map { $0.frame.offsetBy(dx: x, dy: y) }
    }

    /// Where something `length` long begins to lie in the middle of `whole`:
    /// on a whole pixel, or every pixel of a page would be drawn across two.
    static func margin(beside length: CGFloat, in whole: CGFloat, scale: CGFloat) -> CGFloat {
        ((whole - length) / 2 * scale).rounded() / scale
    }
}
