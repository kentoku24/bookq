import BookqCore
import UIKit

/// One slot of the paging strip: 1–2 pages fitted into the slot with
/// `ReaderWork.spreadFit` (shared height, width = ar × h, 5 pt gap) and
/// centred. In right-to-left books the spread's first page sits on the
/// right, as on paper.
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
        /// Page numbers inside the chapter, for a page that does not load.
        var pageNumbers: [Int] = []
        /// The spread is one long strip: this is shown instead of the page.
        var strip: LongStripView.Content?
    }

    struct Style: Equatable {
        var direction: ReadingDirection
        var horizontalInset: CGFloat
        var frameColor: UIColor
    }

    private(set) var spreadIndex = -1
    private(set) var pages: [Int] = []
    private var aspectRatios: [CGFloat] = []
    private var style = Style(direction: .rightToLeft, horizontalInset: 0,
                              frameColor: UIColor(white: 0.12, alpha: 1))
    private var pageViews: [PageImageView] = []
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
        self.style = style
        let shown = content.strip == nil ? pages.count : 0
        while pageViews.count < shown {
            let view = PageImageView()
            pageViews.append(view)
            addSubview(view)
        }
        while pageViews.count > shown {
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

    func updateAspectRatios(_ ratios: [CGFloat]) {
        guard ratios.count == pages.count, ratios != aspectRatios else { return }
        aspectRatios = ratios
        setNeedsLayout()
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
        stripView?.prepareForReuse()
        spreadIndex = -1
        pages = []
        aspectRatios = []
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = bounds.insetBy(dx: style.horizontalInset, dy: 0)
        stripView?.frame = box
        guard box.width > 0, box.height > 0, !pageViews.isEmpty,
              aspectRatios.count == pageViews.count else { return }
        let scale = max(traitCollection.displayScale, 1)
        let gap = ReaderSession.pageGap(scale: scale)
        let fit = ReaderWork.spreadFit(ars: aspectRatios, gap: gap, in: box.size)
        func align(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        var x = box.minX + (box.width - fit.width) / 2
        let y = align(box.minY + (box.height - fit.height) / 2)
        let height = align(fit.height)
        // Left-to-right placement order: manga puts the first page right.
        let order = style.direction == .rightToLeft
            ? Array(pageViews.indices.reversed()) : Array(pageViews.indices)
        for i in order {
            let width = aspectRatios[i] * fit.height
            let minX = align(x)
            pageViews[i].frame = CGRect(x: minX, y: y, width: align(x + width) - minX,
                                        height: height)
            x += width + gap
        }
    }
}
