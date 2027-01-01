import BookqCore
import SwiftUI
import UIKit

/// AsyncImage equivalent backed by `ImagePipeline` (`AsyncImage` cannot
/// send the Bearer header). The image is decoded off-main at this view's
/// own pixel size, so a 200 pt cover never holds a full-page bitmap.
struct RemoteImageView: View {
    let url: URL?
    var contentMode: ContentMode
    /// Reader pages opt in: a failed fetch shows a 再読み込み button that
    /// re-runs the load. Grid covers stay badge-only — they sit inside
    /// Buttons, where a nested control can't live.
    var retryable: Bool
    /// The paired reader opts in: every load asks for the page as if it had
    /// never failed. How often a page may be asked for is counted from the
    /// opening of its book (`PageFailureLedger`), and a shared book has no
    /// one such moment: the pair opens it, joins it, comes back to it.
    var asksAnew: Bool
    /// Multiplies the decode box. A zoom container that magnifies this
    /// view by transform keeps its layout size at 1×, so without this the
    /// page would stay a screen-size bitmap stretched under the zoom. The
    /// paired reader passes `DecodeMath.zoomResolutionFactor` here.
    var resolutionScale: CGFloat
    /// Layout size (points) to decode for, given by a caller that already
    /// knows it — the browse covers pass `BrowseCover.coverSize`, so the
    /// request is the one the grid's cover prefetch built, key for key.
    /// nil = the measured size.
    var decodeSize: CGSize?
    /// Paper the picture is shown on. Only the reader's own pictures have
    /// one; covers and projections stay as they came.
    var tone: Tone
    /// Shown until the image is there, in place of the empty frame and its
    /// book glyph: a coarse picture of the same page the caller already has
    /// (`ReaderSession.previewImage`).
    var standIn: UIImage?
    var onImageLoaded: ((UIImage) -> Void)?
    var onLoadFailed: ((any Error) -> Void)?

    init(url: URL?, contentMode: ContentMode = .fill, retryable: Bool = false,
         asksAnew: Bool = false, resolutionScale: CGFloat = 1, decodeSize: CGSize? = nil,
         tone: Tone = .white,
         standIn: UIImage? = nil,
         onImageLoaded: ((UIImage) -> Void)? = nil,
         onLoadFailed: ((any Error) -> Void)? = nil) {
        self.url = url
        self.contentMode = contentMode
        self.retryable = retryable
        self.asksAnew = asksAnew
        self.resolutionScale = resolutionScale
        self.decodeSize = decodeSize
        self.tone = tone
        self.standIn = standIn
        self.onImageLoaded = onImageLoaded
        self.onLoadFailed = onLoadFailed
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Measured layout size (points) — the decode box is this × scale.
    @State private var size: CGSize = .zero
    /// The last image delivered, tagged with its URL. Only shown while
    /// `url` still matches: a recycled cell must never keep showing the
    /// previous page while the new one loads.
    @State private var loaded: Loaded?
    /// URL whose last load failed (⚠). Tagged for the same reason.
    @State private var failedURL: URL?
    /// Bumped by retry(), and when the server has replaced the picture — the
    /// `.task(id:)` key changes and load() reruns.
    @State private var retryTick = 0
    /// Bumped when a freshly fetched image arrives → 0.15 s fade-in.
    @State private var fadeTick = 0
    /// `standIn` as of now, for a load that began before it arrived.
    @State private var hasStandIn = false

    private struct Loaded {
        let url: URL
        let tone: Tone
        let image: DecodedImage
    }

    /// `.task(id:)` key — url, decode size, and retry generation.
    private struct LoadKey: Hashable {
        var url: URL?
        var request: ImageRequest?
        var tick: Int
        /// `ImageRetry.epoch`: a cover that failed loads again once the
        /// network is back; one that is showing returns at once.
        var networkEpoch: Int
        /// `ImageRetry.asks`: one that is showing is rechecked.
        var asks: Int
    }

    /// nonisolated: read inside the keyframe builder closure.
    nonisolated private static let fadeDuration: TimeInterval = 0.15
    /// Decode boxes are rounded up to this many pixels so small layout
    /// jitter (animations, safe-area changes) reuses one decode instead of
    /// starting a new one per frame.
    private static let boxQuantum: CGFloat = 32

    /// Solid dark-gray stand-in rendered while no image is available.
    /// Keeping the body a single `Image` (only the UIImage value changes on
    /// load) avoids the if/else view-identity swap that left Buttons inside
    /// grid cells with stale hit-test/accessibility frames.
    private static let placeholderImage: UIImage = {
        let size = CGSize(width: 2, height: 3)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor(white: 0.16, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }()

    var body: some View {
        let request = url.flatMap { imageRequest(for: $0) }
        // Read the cache synchronously so a warm image renders on the
        // FIRST pass — an async nil→image swap mid-layout is what left
        // grid-cell Buttons with stale hit-test frames.
        let shown = visibleImage(for: request)
        let failed = url != nil && failedURL == url && shown == nil
        return Image(uiImage: shown ?? standIn ?? Self.placeholderImage)
            .resizable()
            .aspectRatio(contentMode: contentMode)
            // Opacity animation on the same Image — no second view and
            // no identity change, so hit-testing stays as stable as above.
            .keyframeAnimator(initialValue: 1.0, trigger: fadeTick) { content, opacity in
                content.opacity(opacity)
            } keyframes: { _ in
                KeyframeTrack {
                    MoveKeyframe(0.0)
                    LinearKeyframe(1.0, duration: Self.fadeDuration)
                }
            }
            .overlay {
                // A failed fetch must read differently from an in-flight
                // load: filled orange triangle vs the quiet book glyph.
                Image(systemName: failed
                      ? "exclamationmark.triangle.fill" : "book.closed")
                    .font(failed ? .title3 : .body)
                    .foregroundStyle(failed ? .orange : .secondary)
                    .opacity(shown == nil && (failed || standIn == nil) ? 1 : 0)
            }
            // Kept as a separate overlay so the retry Button never shares
            // the status icon's view identity (hit-test stability).
            .overlay(alignment: .bottom) {
                if failed && retryable {
                    Button("再読み込み") { retry() }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.bottom, 8)
                }
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                size = newSize
            }
            .onChange(of: standIn != nil, initial: true) { _, has in hasStandIn = has }
            .task(id: LoadKey(url: url, request: request, tick: retryTick,
                              networkEpoch: ImageRetry.shared.epoch,
                              asks: ImageRetry.shared.asks)) {
                await load(url: url, request: request)
                await recheck()
            }
            .onReceive(ImageRetry.shared.replaced) { replaced in
                if replaced == url { retryTick += 1 }
            }
    }

    // MARK: - Request sizing

    /// Decode box in pixels for the given or measured size; nil until laid out.
    private func imageRequest(for url: URL) -> ImageRequest? {
        var request = Self.imageRequest(
            for: url, layoutSize: decodeSize ?? size, displayScale: displayScale,
            contentMode: contentMode, resolutionScale: resolutionScale,
            aspectRatio: contentMode == .fill
                ? ImagePipeline.shared.aspectRatio(for: url) : nil)
        request?.tone = tone
        return request
    }

    /// The request for a view laid out at `layoutSize` points: the box is
    /// layout × display scale × `resolutionScale` (never below 1×), widened
    /// to cover the frame for aspect-fill, then quantized. nil until the
    /// view has a usable size.
    static func imageRequest(for url: URL, layoutSize: CGSize, displayScale: CGFloat,
                             contentMode: ContentMode, resolutionScale: CGFloat,
                             aspectRatio: CGFloat?) -> ImageRequest? {
        guard layoutSize.width >= 1, layoutSize.height >= 1,
              layoutSize.width.isFinite, layoutSize.height.isFinite else { return nil }
        let zoom = resolutionScale.isFinite ? max(resolutionScale, 1) : 1
        let scale = max(displayScale, 1) * zoom
        var box = CGSize(width: layoutSize.width * scale, height: layoutSize.height * scale)
        if contentMode == .fill {
            box = fillBox(box, aspectRatio: aspectRatio)
        }
        return ImageRequest(url: url, target: .fit(width: quantize(box.width),
                                                   height: quantize(box.height)))
    }

    /// Aspect-fill crops, so the decode must cover the box on both axes —
    /// a plain fit into the box would come out short on one side and be
    /// upscaled. With a known ratio the box is widened (or heightened) to
    /// exactly the fill size; unknown, a square of the long side covers
    /// every ordinary page shape.
    private static func fillBox(_ box: CGSize, aspectRatio: CGFloat?) -> CGSize {
        guard let ratio = aspectRatio, ratio > 0, ratio.isFinite else {
            let side = max(box.width, box.height)
            return CGSize(width: side, height: side)
        }
        if ratio > box.width / box.height {
            return CGSize(width: box.height * ratio, height: box.height)
        }
        return CGSize(width: box.width, height: box.width / ratio)
    }

    private static func quantize(_ pixels: CGFloat) -> Int {
        let steps = (pixels / boxQuantum).rounded(.up)
        return max(Int(min(steps, 4096)) * Int(boxQuantum), Int(boxQuantum))
    }

    // MARK: - Display

    /// What to draw right now: the delivered image for this URL (on the
    /// paper before, until the one on the new paper is here), else any
    /// synchronous cache hit (exact size first, then any size of the same
    /// page), else nil → placeholder.
    private func visibleImage(for request: ImageRequest?) -> UIImage? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image.image }
        let pipeline = ImagePipeline.shared
        if let request, let hit = pipeline.cached(request) { return hit.image }
        return pipeline.cachedAnySize(for: url, on: tone)?.image
    }

    /// Tap-to-retry for `retryable` pages — clears the failure badge and
    /// refires `.task` so load() fetches again (failures are never cached;
    /// server bytes that did not decode are asked for once more).
    private func retry() {
        if let url { ImagePipeline.shared.forgetUndecodable(url) }
        failedURL = nil
        retryTick += 1
    }

    private func load(url: URL?, request: ImageRequest?) async {
        // No cover URL = absent thumb (web shows the neutral placeholder);
        // ⚠️ is reserved for a fetch that actually failed. No request yet
        // = not laid out; the size change re-keys the task.
        guard let url, let request else { return }
        let pipeline = ImagePipeline.shared
        // Already showing at least this much detail (e.g. the view shrank).
        if let loaded, loaded.url == url, loaded.tone == request.tone,
           loaded.image.covers(request.target), !isOutdated(loaded.image, url) { return }
        if let hit = pipeline.cached(request) {
            present(hit, for: request, fadeIn: false)
            return
        }
        // A refire (url change, resize, retry) must not inherit an old
        // failure badge — show the quiet loading glyph until this resolves.
        if failedURL == url { failedURL = nil }
        // Something of this page is already on screen (smaller decode or
        // a cached stand-in) → swap in place; fade only from the placeholder.
        let fadeIn = loaded?.url != url && pipeline.cachedAnySize(for: url, on: request.tone) == nil
        if asksAnew { pipeline.reopenPages(under: [url]) }
        // `.cancelled` without our own task being cancelled means the
        // pipeline's scope changed mid-load (login / server switch) — the
        // retry runs in the new scope. Bounded so it can never spin; the
        // last one is a failure like any other, or the view would look as
        // if it were still loading.
        var timesCalledOff = 0
        while true {
            do {
                let image = try await pipeline.image(request, priority: .high)
                // `.task(id:)` cancels this task when url/size change; a late
                // result must not overwrite the newer page.
                guard !Task.isCancelled else { return }
                present(image, for: request, fadeIn: fadeIn)
                if isOutdated(image, url) { continue }
                return
            } catch ImagePipelineError.cancelled where timesCalledOff < 2 {
                if Task.isCancelled { return }
                timesCalledOff += 1
            } catch {
                if Task.isCancelled { return }
                failedURL = url
                onLoadFailed?(error)
                return
            }
        }
    }

    /// Covers and thumbnails only: a page keeps still while it is read.
    private static func followsTheServer(_ url: URL) -> Bool {
        ImageCacheClass.of(path: url.path) == .thumbnail
    }

    /// The server has another picture by now. This one stays until that one
    /// is here.
    private func isOutdated(_ image: DecodedImage, _ url: URL) -> Bool {
        Self.followsTheServer(url) && !ImagePipeline.shared.isCurrent(image, for: url)
    }

    /// After the picture is up, so that asking about it delays nothing.
    private func recheck() async {
        guard ImageRetry.shared.asks > 0, !Task.isCancelled, let url,
              Self.followsTheServer(url) else { return }
        await ImagePipeline.shared.recheck(url)
    }

    private func present(_ image: DecodedImage, for request: ImageRequest, fadeIn: Bool) {
        loaded = Loaded(url: request.url, tone: request.tone, image: image)
        failedURL = nil
        // A stand-in is replaced in place.
        if fadeIn && !hasStandIn && !reduceMotion { fadeTick &+= 1 }
        onImageLoaded?(image.image)
        // Opt-in measurement: a browse cell waiting for this cover is done.
        PerfMonitor.shared?.coverShown(request.url)
    }
}
