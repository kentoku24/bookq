import BookqCore
import UIKit

/// One slot of the paging strip: 1–2 pages placed in the slot by
/// `SpreadPlacement`, as the page curl places them too.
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
        var requests: [ImageRequest?]
    }

    struct Style: Equatable {
        var direction: ReadingDirection
        var horizontalInset: CGFloat
        var frameColor: UIColor
    }

    /// A page has another bitmap on screen.
    var onDisplay: ((_ page: Int) -> Void)?

    private(set) var spreadIndex = -1
    private(set) var pages: [Int] = []
    private var aspectRatios: [CGFloat] = []
    private var style = Style(direction: .rightToLeft, horizontalInset: 0,
                              frameColor: UIColor(white: 0.12, alpha: 1))
    private var pageViews: [PageImageView] = []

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

    /// Show `content`. Re-configuring the same spread keeps the page views
    /// (and their bitmaps) and only updates what changed.
    func configure(_ content: Content, style: Style, pipeline: ImagePipeline,
                   priority: ImagePriority,
                   onAspectRatio: @escaping (_ page: Int, _ ratio: CGFloat,
                                             _ laidOut: CGFloat?) -> Void) {
        if content.spread != spreadIndex || content.pages != pages {
            for view in pageViews { view.prepareForReuse() }
        }
        spreadIndex = content.spread
        pages = content.pages
        aspectRatios = content.aspectRatios
        self.style = style
        while pageViews.count < pages.count {
            let view = PageImageView()
            pageViews.append(view)
            addSubview(view)
        }
        while pageViews.count > pages.count {
            let view = pageViews.removeLast()
            view.prepareForReuse()
            view.removeFromSuperview()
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
            view.setRequest(content.requests[safe: i] ?? nil, pipeline: pipeline,
                            priority: priority)
        }
        setNeedsLayout()
    }

    func updateAspectRatios(_ ratios: [CGFloat]) {
        guard ratios.count == pages.count, ratios != aspectRatios else { return }
        aspectRatios = ratios
        setNeedsLayout()
    }

    func setFrameColor(_ color: UIColor) {
        style.frameColor = color
        for view in pageViews { view.frameColor = color }
    }

    func setPriority(_ priority: ImagePriority) {
        for view in pageViews { view.setPriority(priority) }
    }

    func setResolutionFactor(_ factor: CGFloat) {
        for view in pageViews { view.setResolutionFactor(factor) }
    }

    /// Every page has its own bitmap up (the perf monitor's "shown") — a
    /// placeholder thumbnail does not count, or a jump would be timed to
    /// the thumbnail instead of the page.
    var showsAllPages: Bool {
        !pageViews.isEmpty && pageViews.allSatisfy { $0.showsOwnImage }
    }

    /// The bitmap on screen for `page`, if this spread has it.
    func displayedImage(ofPage page: Int) -> UIImage? {
        pages.firstIndex(of: page).flatMap { pageViews[safe: $0]?.displayedImage }
    }

    func finishFades() {
        for view in pageViews { view.finishFade() }
    }

    /// Some page lies at least partly inside `rect` of `view` — on screen
    /// when `rect` is the viewport (the perf monitor's "visible").
    func hasPage(inside rect: CGRect, of view: UIView) -> Bool {
        pageViews.contains { page in
            let overlap = page.convert(page.bounds, to: view).intersection(rect)
            return !overlap.isNull && overlap.width >= 1 && overlap.height >= 1
        }
    }

    /// Re-request every failed page (VoiceOver's 再読み込み action).
    func retryFailedPages() -> Bool {
        var any = false
        for view in pageViews where view.failed {
            view.retry()
            any = true
        }
        return any
    }

    func prepareForReuse() {
        for view in pageViews { view.prepareForReuse() }
        onDisplay = nil
        spreadIndex = -1
        pages = []
        aspectRatios = []
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = bounds.insetBy(dx: style.horizontalInset, dy: 0)
        guard aspectRatios.count == pageViews.count else { return }
        let scale = max(traitCollection.displayScale, 1)
        let frames = SpreadPlacement.frames(aspectRatios: aspectRatios, direction: style.direction,
                                            in: box, gap: ReaderSession.pageGap(scale: scale),
                                            scale: scale)
        for (view, frame) in zip(pageViews, frames) { view.frame = frame }
    }
}
