import BookqCore
import UIKit

/// One page of a spread: the bitmap, a quiet frame while it loads, and a
/// failure state that names the page, says what is wrong with it
/// (`PageFailure`) and has a retry button.
///
/// The view never decodes. It asks `ImagePipeline` for the request the
/// session built (`ReaderSession.pageRequest`) — the same key prefetch
/// used — so a warmed page appears in the very first layout pass with no
/// placeholder flash. Reused across pages by `SpreadView`; every reuse
/// cancels the previous load so a late result can never paint the wrong
/// page.
///
/// The frame may show only a part of the page, without its margins
/// (`ImageRequest.Target.crop`). Whatever stands in for the page's own
/// bitmap lies where that part of the page belongs, so nothing moves when
/// the page itself arrives.
///
/// A page that is not in memory first shows what memory has of it: another
/// decode of its own bytes, else the page list's or the
/// scrubber's thumbnail of it (`ImagePipeline.cachedPlaceholder`) — so a
/// jump lands on the page, coarse, instead of an empty frame. A thumbnail
/// is only a placeholder: it reports no aspect ratio, does not count as
/// the page being shown (`showsOwnImage`), keeps the spinner, and gives
/// way to the ⚠ frame when the page itself fails.
///
/// With none of these in memory the volume's preview of the page stands in
/// (`PreviewStore`). It is a placeholder too, but it is what a page on a
/// slow line looks like for seconds: no spinner turns over it, and a
/// failed page keeps it under the ⚠.
///
/// A page that cannot be opened is asked for once more right away, before
/// the reader hears of it; after that only 再読み込み asks. One that failed
/// on the way loads again when it becomes the page being read, and when the
/// network returns.
@MainActor
final class PageImageView: UIView {
    /// Delay before the spinner appears: a load that finishes sooner
    /// (disk cache, nearby prefetch) shows no loading UI at all.
    nonisolated static let spinnerDelay: Duration = .milliseconds(300)
    nonisolated static let fadeDuration: TimeInterval = 0.15
    /// Zoomed re-decodes are capped at this multiple of the normal box.
    nonisolated static let maxResolutionFactor = DecodeMath.maxZoomResolutionFactor
    /// How far a small picture's shape may be off the frame's (relative) and
    /// still be a matter of rounding.
    nonisolated static let previewShapeTolerance: CGFloat = 0.02

    /// Real aspect ratio (w/h) of the page once a bitmap is known.
    var onAspectRatio: ((CGFloat) -> Void)?
    /// Another bitmap is on screen, of whichever kind, or none any more.
    var onDisplay: (() -> Void)?
    /// The page's preview, when one is ready.
    var preview: (() -> UIImage?)?
    /// `isAwaitingPage` may have changed.
    var onLoading: (() -> Void)?
    /// `shownFailure` changed.
    var onFailureChange: (() -> Void)?
    /// The page's number inside its chapter, counted from 1.
    var pageNumber: Int? {
        didSet { failureNumber.text = pageNumber.map(String.init) }
    }

    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let failureStack = UIStackView()
    private let failureIcon = UIImageView()
    let failureNumber = UILabel()
    let failureMessage = UILabel()
    let retryButton = UIButton(type: .system)

    private var pipeline: ImagePipeline = .shared
    /// Request at the normal (1×) box, as built by the session.
    private(set) var request: ImageRequest?
    /// Request actually being shown/loaded (box × resolution factor).
    private var activeRequest: ImageRequest?
    private var priority: ImagePriority = .normal
    private var resolutionFactor: CGFloat = 1
    /// URL of the page whose bitmap is on screen — a stand-in of the same
    /// page may stay up while a different size decodes, another page's may
    /// not.
    private var shownURL: URL?
    /// The bitmap on screen is another rendition of the page (a
    /// thumbnail), not a decode of the page's own bytes.
    private(set) var showsPlaceholder = false
    /// That rendition is the volume's preview.
    private(set) var showsPreview = false
    /// The paper the thumbnail or the preview was put up on.
    private var placeholderTone = Tone.white
    /// What the page's own bitmap on screen was asked for as; nil for a
    /// stand-in of it.
    private var shownRequest: ImageRequest?
    /// The part of the page that the bitmap on screen shows. nil: it is to be
    /// fitted into the frame, whatever that is made for.
    private var shownCrop: PageCrop?
    private var loadTask: Task<Void, Never>?
    private var spinnerTask: Task<Void, Never>?
    /// How the last load ended, if not with the page.
    private(set) var failure: PageFailure?
    var failed: Bool { failure != nil }
    /// The failure the page's place tells of: only over an empty frame or
    /// a preview, so not while an earlier decode of the page is still up.
    private(set) var shownFailure: PageFailure? {
        didSet {
            guard shownFailure != oldValue else { return }
            showOrHideFailure()
            failureMessage.text = shownFailure?.text
            setNeedsLayout()
            onFailureChange?()
        }
    }

    /// The bitmap on screen; nil while the page is an empty frame.
    var displayedImage: UIImage? { imageView.image }
    /// A decode of the page's own bytes is on screen — not just a
    /// placeholder thumbnail (the perf monitor's "shown").
    var showsOwnImage: Bool { displayedImage != nil && !showsPlaceholder }
    /// The ⚠ + 再読み込み overlay is up.
    var isShowingFailure: Bool { shownFailure != nil }
    /// The page is being loaded and is not on screen yet.
    var isAwaitingPage: Bool { loadTask != nil && !showsOwnImage }
    /// Also while an earlier decode of it is.
    var isLoading: Bool { loadTask != nil }
    /// The paper of the page's own bitmap on screen.
    var shownTone: Tone? { shownRequest?.tone }
    /// The spinner turns, or will unless the page comes first.
    var hasSpinner: Bool { spinnerTask != nil || spinner.isAnimating }
    /// Something should tell that the page is still on its way.
    private var wantsSpinner: Bool {
        backdrop == nil && (shownURL == nil || (showsPlaceholder && !showsPreview))
    }
    /// The placeholder on screen is on the paper before.
    private var isPlaceholderStale: Bool {
        showsPlaceholder && request.map { $0.tone != placeholderTone } == true
    }
    /// The overlay in words, for VoiceOver.
    var failureNote: String? {
        shownFailure.map { failure in
            (pageNumber.map { "\($0) ページ目 " } ?? "") + failure.text
        }
    }

    /// Whether a failed page shows a button to load it again.
    var offersRetry = true {
        didSet { retryButton.isHidden = !offersRetry }
    }

    // For the pieces of a long strip, which fail as one page
    // (`LongStripView`):

    /// Whether a page that cannot be opened is asked for once more here.
    var asksAgain = true
    /// Whether the words and the button are shown here.
    var tellsFailure = true {
        didSet { showOrHideFailure() }
    }
    /// How far down they are centred, as far as they fit; nil: halfway.
    var failureCenterY: CGFloat? {
        didSet { if failureCenterY != oldValue { setNeedsLayout() } }
    }
    /// What 再読み込み does, if not to load this view again.
    var onRetry: (() -> Void)?
    /// Whether something lies over this view that goes as soon as the page
    /// is there. Fading in, the page would not be there yet.
    var isCovered: (() -> Bool)?
    /// What an empty frame shows: `part` (0 to 1) of the page's preview. The
    /// piece replaces it in place.
    struct Backdrop: Equatable {
        var image: UIImage
        var part: CGRect
    }
    var backdrop: Backdrop? {
        didSet {
            guard backdrop != oldValue else { return }
            if backdrop != nil { stopSpinner() }
            applyFrameColor()
        }
    }

    /// Few pages ever fail. The words join the view and are laid out with the
    /// first failure: every page that came in during a turn paid for them out
    /// of its slide.
    private func showOrHideFailure() {
        failureStack.isHidden = shownFailure == nil || !tellsFailure
        guard !failureStack.isHidden else { return }
        if failureStack.superview == nil { addSubview(failureStack) }
        applyFrameColor()
        setNeedsLayout()
    }

    var frameColor: UIColor = UIColor(white: 0.12, alpha: 1) {
        didSet {
            if frameColor != oldValue { colourWords() }
            applyFrameColor()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        clipsToBounds = true
        isAccessibilityElement = false

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        addSubview(imageView)

        spinner.hidesWhenStopped = true
        addSubview(spinner)

        failureIcon.image = UIImage(systemName: "exclamationmark.triangle.fill")
        failureIcon.tintColor = .systemOrange
        failureIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title2)
        failureIcon.contentMode = .scaleAspectFit

        failureNumber.font = .preferredFont(forTextStyle: .title2)
        failureMessage.font = .preferredFont(forTextStyle: .subheadline)
        failureMessage.numberOfLines = 0
        failureMessage.textAlignment = .center

        // An outline: a fill would sit between the words and the paper.
        var config = UIButton.Configuration.plain()
        config.background.strokeWidth = 1
        config.title = "再読み込み"
        config.cornerStyle = .capsule
        config.buttonSize = .medium
        retryButton.configuration = config
        retryButton.addAction(UIAction { [weak self] _ in
            if let onRetry = self?.onRetry { onRetry() } else { self?.retry() }
        }, for: .primaryActionTriggered)
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        // 44 pt minimum touch target (HIG).
        NSLayoutConstraint.activate([
            retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            retryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])

        failureStack.axis = .vertical
        failureStack.alignment = .center
        failureStack.spacing = 12
        failureStack.isLayoutMarginsRelativeArrangement = true
        failureStack.insetsLayoutMarginsFromSafeArea = false
        failureStack.layer.cornerRadius = 12
        for part in [failureIcon, failureNumber, failureMessage, retryButton] {
            failureStack.addArrangedSubview(part)
        }
        failureStack.isHidden = true

        colourWords()
        applyFrameColor()
        NotificationCenter.default.addObserver(
            self, selector: #selector(networkReturned),
            name: ImageRetry.networkReturnedNotification, object: nil)
    }

    /// The network came back while the page was on its way. That request may
    /// have gone out before: if it fails, the page is asked for once more.
    /// Only once until it is here or has failed for the reader to see: a
    /// request that gets no answer makes the app look for the server, so on
    /// a line that drops only the pages every one would come with a signal.
    private enum Return { case none, whileLoading, askedAgain }
    private var networkReturn = Return.none

    /// The app found the server again (`AppModel.onlineRecovered`: a
    /// request got through, or the app came back to the foreground).
    @objc private func networkReturned() {
        if failure == .temporary {
            load()
        } else if loadTask != nil, networkReturn == .none {
            networkReturn = .whileLoading
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fitImage()
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard !failureStack.isHidden else { return }
        // Half a landscape spread can be narrower than the words.
        var size = failureStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let widest = max(bounds.width - 16, 0)
        if size.width > widest {
            size = failureStack.systemLayoutSizeFitting(
                CGSize(width: widest, height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        }
        let top = failureCenterY.map {
            max(min($0 - size.height / 2, bounds.height - size.height), 0)
        } ?? bounds.midY - size.height / 2
        failureStack.frame = CGRect(x: bounds.midX - size.width / 2, y: top,
                                    width: size.width, height: size.height)
    }

    // MARK: - Configuration

    /// Point the view at a page. Same request → only the priority may
    /// change; a different page clears the old bitmap first. `failure`: how
    /// the page has failed already, so that this new view of it does not ask
    /// for it again.
    func setRequest(_ request: ImageRequest?, pipeline: ImagePipeline,
                    priority: ImagePriority, failure: PageFailure? = nil) {
        if request == self.request, pipeline === self.pipeline {
            setPriority(priority)
            return
        }
        let samePart = request?.target.piece == self.request?.target.piece
        if isShowingFailure, let request, samePart, request.url == self.request?.url,
           pipeline === self.pipeline {
            // The page is wanted in another size or cut, or on another paper.
            // That is no reason to ask for it again, let alone to keep all
            // other pages waiting meanwhile: whatever does ask next takes the
            // new request.
            self.request = request
            resolutionFactor = 1
            previewArrived()
            fitImage()
            setPriority(priority)
            return
        }
        // The same page in another size can join the bytes that are out.
        if request?.url != self.request?.url || pipeline !== self.pipeline {
            networkReturn = .none
        }
        self.pipeline = pipeline
        self.priority = priority
        self.request = request
        resolutionFactor = 1
        if request?.url != shownURL || !samePart { clearImage() }
        fitImage()
        guard let failure, request != nil else { return load() }
        cancelLoad()
        activeRequest = nil
        showFailure(failure)
        onLoading?()
    }

    /// Visible pages load ahead of their off-screen neighbours; a page
    /// that becomes current mid-load is re-requested at the higher
    /// priority (the pipeline joins the same job and raises it). One that
    /// failed on the way while off screen is asked for again: the network
    /// may be back.
    func setPriority(_ priority: ImagePriority) {
        guard priority != self.priority else { return }
        let raised = priority > self.priority
        self.priority = priority
        if raised, loadTask != nil || failure == .temporary { load() }
    }

    /// Zoom ≥ 1.5× re-decodes the page at a larger box so detail holds up;
    /// back at 1× the normal box returns. The current bitmap stays up
    /// until the new one is ready. A page that shows ⚠ is not asked for
    /// again for that, as in `setRequest`.
    func setResolutionFactor(_ factor: CGFloat) {
        let clamped = min(max(factor, 1), Self.maxResolutionFactor)
        guard clamped != resolutionFactor else { return }
        resolutionFactor = clamped
        if !isShowingFailure { load() }
    }

    func prepareForReuse() {
        cancelLoad()
        networkReturn = .none
        request = nil
        activeRequest = nil
        resolutionFactor = 1
        onAspectRatio = nil
        onDisplay = nil
        preview = nil
        onLoading = nil
        onFailureChange = nil
        pageNumber = nil
        clearImage()
    }

    /// Previews became ready: fills a frame that has nothing to show, and
    /// replaces a placeholder still on the paper before. Any other image that
    /// is up stays.
    func previewArrived() {
        guard let request, shownURL == nil || isPlaceholderStale, let preview = preview?() else { return }
        stopSpinner()
        presentPlaceholder(preview, url: request.url, isPreview: true)
    }

    /// 再読み込み: the user asks for the page again, so bytes the server
    /// sent before that did not decode are fetched once more.
    func retry() {
        if let url = request?.url { pipeline.forgetUndecodable(url) }
        load()
    }

    // MARK: - Loading

    /// The request a page zoomed by `factor` re-decodes at: the frame's
    /// pixels times `factor` (`PageRenderer.zoomedSize`). A 1× box is grown by
    /// `factor` (≤ `maxResolutionFactor` in practice), in
    /// `ReaderSession.decodeQuantum` steps, capped at 128 steps a side.
    nonisolated static func zoomedRequest(_ base: ImageRequest,
                                          factor: CGFloat) -> ImageRequest {
        if case .exact(let width, let height, let crop) = base.target {
            let size = PageRenderer.zoomedSize(width: width, height: height, zoom: factor)
            var zoomed = base
            zoomed.target = .exact(width: size.width, height: size.height, crop: crop)
            return zoomed
        }
        guard factor > 1, case .fit(let width, let height) = base.target else {
            return base
        }
        let quantum = CGFloat(ReaderSession.decodeQuantum)
        func grow(_ pixels: Int) -> Int {
            let steps = (CGFloat(pixels) * factor / quantum).rounded(.up)
            return Int(min(steps, 128)) * ReaderSession.decodeQuantum
        }
        var zoomed = base
        zoomed.target = .fit(width: grow(width), height: grow(height))
        return zoomed
    }

    func load() {
        defer { onLoading?() }
        cancelLoad()
        failure = nil
        shownFailure = nil
        guard let base = request else {
            activeRequest = nil
            return
        }
        let target = Self.zoomedRequest(base, factor: resolutionFactor)
        activeRequest = target
        // A piece called back to the paper it is still on: by now this may be
        // the only place that has it.
        if target.target.piece != nil, target == shownRequest { return }
        // Synchronous hit: the bitmap is drawn in this very layout pass.
        if let hit = pipeline.cached(target) {
            present(hit, as: target, url: base.url, fade: false)
            return
        }
        // A different size of the same page keeps the screen filled while
        // the right one decodes (rotation, zoom, a smaller prefetch). With
        // none, a thumbnail of the page already in memory (the page list
        // or the scrubber drew it) stands in — never fetched for this —
        // and without one the page's preview. Not for a piece of a long
        // strip: those bitmaps are of the whole page.
        if base.target.piece == nil, shownURL != base.url || showsPlaceholder {
            if let standIn = pipeline.cachedStandIn(for: base) {
                present(standIn, as: nil, url: base.url, fade: false)
            } else if shownURL != base.url || showsPreview || isPlaceholderStale {
                if let thumbnail = pipeline.cachedPlaceholder(forPage: base.url, on: base.tone) {
                    presentPlaceholder(thumbnail.image, url: base.url)
                } else if let preview = preview?() {
                    presentPlaceholder(preview, url: base.url, isPreview: true)
                }
            }
        }
        if wantsSpinner { scheduleSpinner() }
        let pipeline = self.pipeline
        let priority = self.priority
        loadTask = Task { [weak self] in
            // `.cancelled` while our own task is alive means the pipeline's
            // scope changed (login / server switch): retry in the new one.
            // Bounded so it can never spin; the last one is a failure like
            // any other, or the frame would go on waiting for the page.
            var askedAgain = false
            var timesCalledOff = 0
            while true {
                do {
                    let image = try await pipeline.image(target, priority: priority)
                    guard !Task.isCancelled, let self, self.activeRequest == target else { return }
                    let fade = self.shownURL != target.url && self.backdrop == nil
                        && self.isCovered?() != true
                    self.loadTask = nil
                    self.networkReturn = .none
                    self.present(image, as: target, url: target.url, fade: fade)
                    self.onLoading?()
                    return
                } catch ImagePipelineError.cancelled where timesCalledOff < 3 {
                    if Task.isCancelled { return }
                    timesCalledOff += 1
                } catch {
                    guard !Task.isCancelled, let self, self.activeRequest == target else { return }
                    let failure = PageFailure(error)
                    if failure == .temporary, self.networkReturn == .whileLoading {
                        self.networkReturn = .askedAgain
                        return self.load()
                    }
                    if failure == .unreadable, self.asksAgain, !askedAgain,
                       pipeline.allowsSecondAsk(for: target.url) {
                        askedAgain = true
                        continue
                    }
                    self.loadTask = nil
                    self.showFailure(failure)
                    self.onLoading?()
                    return
                }
            }
        }
    }

    /// Gives up on the page; what is shown stays.
    func stopLoading() { cancelLoad() }

    private func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        stopSpinner()
    }

    private func stopSpinner() {
        spinnerTask?.cancel()
        spinnerTask = nil
        spinner.stopAnimating()
    }

    private func scheduleSpinner() {
        spinnerTask?.cancel()
        spinnerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.spinnerDelay)
            guard !Task.isCancelled, let self, self.wantsSpinner, !self.failed else { return }
            self.spinner.startAnimating()
        }
    }

    /// A thumbnail or the preview of this page while its own bitmap loads.
    /// No fade (it is the first thing on an empty frame, and the page
    /// replaces it in place) and no aspect ratio: a thumbnail's rounded
    /// pixel size must not re-lay the spread out.
    private func presentPlaceholder(_ image: UIImage, url: URL, isPreview: Bool = false) {
        imageView.layer.removeAllAnimations()
        imageView.alpha = 1
        imageView.image = image
        shownURL = url
        shownRequest = nil
        shownCrop = .whole
        showsPlaceholder = true
        showsPreview = isPreview
        placeholderTone = request?.tone ?? .white
        fitImage()
        applyFrameColor()
        onDisplay?()
    }

    private func present(_ image: DecodedImage, as request: ImageRequest?, url: URL, fade: Bool) {
        stopSpinner()
        shownFailure = nil
        imageView.image = image.image
        shownURL = url
        shownRequest = request
        // A format that can only be read whole is shown whole.
        shownCrop = request == nil || request?.target.crop == image.crop ? image.crop : nil
        showsPlaceholder = false
        showsPreview = false
        fitImage()
        applyFrameColor()
        if fade && !UIAccessibility.isReduceMotionEnabled {
            imageView.alpha = 0
            UIView.animate(withDuration: Self.fadeDuration, delay: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.imageView.alpha = 1
            }
        } else {
            imageView.layer.removeAllAnimations()
            imageView.alpha = 1
        }
        onAspectRatio?(image.aspectRatio)
        onDisplay?()
    }

    /// The page has been on screen at full strength already, on the turning
    /// paper: whatever is still fading in is there now.
    func finishFade() {
        imageView.layer.removeAllAnimations()
    }

    private func showFailure(_ failure: PageFailure) {
        // A thumbnail is not the page: the frame empties and gets the ⚠ +
        // 再読み込み, or the reader could not tell a failed page from a
        // coarse one. Its preview stays: it is all there is to read, and
        // the ⚠ goes on top of it.
        if showsPlaceholder, !showsPreview { clearImage() }
        networkReturn = .none
        self.failure = failure
        stopSpinner()
        if shownURL == nil, let url = request?.url, let preview = preview?() {
            presentPlaceholder(preview, url: url, isPreview: true)
        }
        // A stand-in of this page may stay; only a frame without the page's
        // own pixels gets the ⚠.
        guard shownURL == nil || showsPreview else { return }
        shownFailure = failure
        onDisplay?()
    }

    private func clearImage() {
        imageView.layer.removeAllAnimations()
        imageView.image = nil
        imageView.alpha = 1
        shownURL = nil
        shownRequest = nil
        shownCrop = nil
        showsPlaceholder = false
        showsPreview = false
        failure = nil
        shownFailure = nil
        applyFrameColor()
    }

    /// A preview is a few hundred pixels, each side rounded: fitted, it
    /// would leave a hairline of the frame along one edge that the page
    /// then covers. One that is clearly of another shape than the frame
    /// (the page's size is not known yet) is not stretched.
    static func isPreview(_ size: CGSize, shapedLike frame: CGSize) -> Bool {
        isShaped(size, like: frame, within: previewShapeTolerance)
    }

    private static func isShaped(_ size: CGSize, like frame: CGSize,
                                 within tolerance: CGFloat) -> Bool {
        guard size.height > 0, frame.height > 0 else { return false }
        let ratio = frame.width / frame.height
        return abs(size.width / size.height - ratio) <= ratio * tolerance
    }

    /// Puts the bitmap where the part of the page it shows belongs.
    private func fitImage() {
        guard let target = request?.target, let size = imageView.image?.size else { return }
        guard target.piece == nil else {
            // Pieces must meet: not even a hair of the frame may show between.
            imageView.frame = bounds
            imageView.contentMode = .scaleToFill
            return
        }
        let place = shownCrop.map { target.crop.place(of: $0, in: bounds) } ?? bounds
        imageView.frame = place
        imageView.contentMode = Self.fills(place.size, with: size, of: shownKind, for: target)
            ? .scaleToFill : .scaleAspectFit
    }

    /// What a bitmap is of its page.
    enum Kind { case page, thumbnail, preview }

    private var shownKind: Kind { showsPreview ? .preview : showsPlaceholder ? .thumbnail : .page }

    /// Whether a bitmap of `size` is stretched over `place`. Not a page whose
    /// shape was not known before: it is fitted into the frame made for it,
    /// until the frame is made anew.
    private static func fills(_ place: CGSize, with size: CGSize, of kind: Kind,
                              for target: ImageRequest.Target) -> Bool {
        guard case .exact = target else {
            return kind == .preview && isPreview(size, shapedLike: place)
        }
        return kind == .page ? isShaped(size, like: place, within: PageRenderer.shapeTolerance)
            : isPreview(size, shapedLike: place)
    }

    /// What this view shows in a frame of that size, whether or not it has
    /// been laid out in one yet.
    func picture(in frame: CGSize) -> CurlPicture? {
        guard let image = displayedImage, let target = request?.target, target.piece == nil
        else { return nil }
        return Self.picture(image, showing: shownCrop, of: shownKind, for: target, in: frame)
    }

    /// The same of a bitmap that no view shows, which has `crop` of the page.
    static func picture(_ image: UIImage, showing crop: PageCrop?, of kind: Kind,
                        for target: ImageRequest.Target, in frame: CGSize) -> CurlPicture {
        guard frame.width > 0, frame.height > 0, image.size.width > 0, image.size.height > 0
        else { return CurlPicture(image: image) }
        guard let crop, crop != target.crop else {
            // The paper fits what is not quite of the frame's shape
            // (`CurlScene.Print.fit`); a preview is stretched to it.
            let isStretched = fills(frame, with: image.size, of: kind, for: target)
                && !isShaped(image.size, like: frame, within: PageRenderer.shapeTolerance)
            guard isStretched else { return CurlPicture(image: image) }
            return CurlPicture(image: image, place: CGRect(x: 0, y: 0, width: 1, height: 1),
                               shape: frame.width / frame.height)
        }
        var place = target.crop.place(of: crop, in: CGRect(origin: .zero, size: frame))
        if !fills(place.size, with: image.size, of: kind, for: target) {
            let scale = min(place.width / image.size.width, place.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            place = CGRect(x: place.midX - size.width / 2, y: place.midY - size.height / 2,
                           width: size.width, height: size.height)
        }
        return CurlPicture(image: image, place: CGRect(
            x: place.minX / frame.width, y: place.minY / frame.height,
            width: place.width / frame.width, height: place.height / frame.height),
            shape: frame.width / frame.height)
    }

    /// The frame (slightly lighter than the reader background) marks where
    /// the page will land until its bitmap covers it.
    private func applyFrameColor() {
        backgroundColor = shownURL == nil && backdrop == nil ? frameColor : .clear
        layer.contents = shownURL == nil ? backdrop?.image.cgImage : nil
        layer.contentsRect = backdrop?.part ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        guard !failureStack.isHidden else { return }
        // Over a preview, whose colours can be any, the words bring the
        // ground they are made for.
        let isOverPreview = showsPreview || backdrop != nil
        failureStack.backgroundColor = isOverPreview ? frameColor.withAlphaComponent(0.88) : nil
        failureStack.directionalLayoutMargins = isOverPreview
            ? NSDirectionalEdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14) : .zero
        setNeedsLayout()
    }

    private func colourWords() {
        let words = Self.wordColor(on: frameColor)
        spinner.color = words.withAlphaComponent(0.67)
        failureNumber.textColor = words
        failureMessage.textColor = words
        retryButton.configuration?.baseForegroundColor = words
        retryButton.configuration?.background.strokeColor = words.withAlphaComponent(0.5)
    }

    /// Black or white, whichever is further from `ground`. Night paper lies
    /// so far between the two that any grey would be too close to it.
    static func wordColor(on ground: UIColor) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard ground.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return .white }
        let luminance = 0.2126 * pow(red, 2.2) + 0.7152 * pow(green, 2.2) + 0.0722 * pow(blue, 2.2)
        // Where black and white stand out equally (WCAG contrast).
        return luminance > 0.18 ? .black : .white
    }
}
