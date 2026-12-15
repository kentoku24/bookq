import SwiftUI
import UIKit

/// Compatibility facade over ImagePipeline. Existing view call sites keep
/// the small URL-based API while the pipeline owns memory/disk separation,
/// background preparation, dedupe, prefetch generations, and scoped epochs.
@MainActor
final class RemoteImageLoader: ObservableObject {
    static let shared = RemoteImageLoader(pipeline: .shared)

    private struct MissingImageFetcher: Error {}

    private let pipeline: ImagePipeline
    private var explicitScope: String?
    private var batchingConfiguration = false

    var api: BookqAPI? {
        didSet { configurePipelineIfNeeded() }
    }
    /// SW cache-first equivalent: resolve a remote URL to a downloaded
    /// offline file before hitting the network.
    var offlineResolver: (@Sendable (URL) -> URL?)? {
        didSet { configurePipelineIfNeeded() }
    }
    /// Network fetch seam — tests inject a stub to hold a fetch in-flight.
    /// The legacy closure cannot represent validators, so its bytes are
    /// treated as unvalidated fresh data.
    var fetcher: (@Sendable (URL) async throws -> Data)? {
        didSet { configurePipelineIfNeeded() }
    }

    init(pipeline: ImagePipeline? = nil) {
        // Isolated test loaders intentionally have no disk root. The shared
        // production facade uses ImagePipeline.shared's scoped persistent cache.
        self.pipeline = pipeline ?? ImagePipeline(diskRoot: nil)
    }

    /// Production configuration from AppModel. Scope is stable across token
    /// refreshes but changes across server/account boundaries.
    func configure(scope: String,
                   api: BookqAPI,
                   offlineResolver: (@Sendable (URL) -> URL?)?) {
        explicitScope = scope
        batchingConfiguration = true
        self.api = api
        self.offlineResolver = offlineResolver
        batchingConfiguration = false
        configurePipeline()
    }

    private func configurePipelineIfNeeded() {
        guard !batchingConfiguration else { return }
        configurePipeline()
    }

    private func configurePipeline() {
        let api = self.api
        let legacyFetcher = self.fetcher
        let offlineResolver = self.offlineResolver
        let scope = explicitScope ?? api?.baseURL.absoluteString ?? "isolated"
        pipeline.configure(
            scope: scope,
            fetcher: { url, validator in
                if let legacyFetcher {
                    return .data(try await legacyFetcher(url), etag: nil)
                }
                guard let api else { throw MissingImageFetcher() }
                return try await api.imageFetch(url: url, validator: validator)
            },
            offlineResolver: offlineResolver)
    }

    /// Build the pipeline request for a legacy URL-only call. `w` is part of
    /// the URL and therefore the byte identity already; retaining it in the
    /// request makes fast/full rendition identity explicit for diagnostics
    /// and future call-site-supplied purposes.
    static func request(for url: URL,
                        purpose: ImageRequest.Purpose? = nil) -> ImageRequest {
        let width = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "w" }?
            .value
            .flatMap(Int.init)
        return ImageRequest(
            url: url,
            purpose: purpose ?? inferredPurpose(for: url),
            variantWidth: width)
    }

    static func inferredPurpose(for url: URL) -> ImageRequest.Purpose {
        let path = url.path
        if path.contains("/thumb/") || path.contains("/thumb-sprite") {
            return .cover
        }
        return .pageFull
    }

    func image(for url: URL, purpose: ImageRequest.Purpose? = nil) -> UIImage? {
        pipeline.cachedImage(for: Self.request(for: url, purpose: purpose))
    }

    func load(_ url: URL, purpose: ImageRequest.Purpose? = nil) async -> UIImage? {
        let request = Self.request(for: url, purpose: purpose)
        let urlString = url.absoluteString
        let isCover = request.purpose == .cover
        if let hit = pipeline.cachedImage(for: request),
           !pipeline.cachedImageNeedsRevalidation(for: request) {
            PerfMonitor.shared.mark(
                isCover ? "bookq.ux.coverCacheHit" : "bookq.ux.pageCacheHit",
                meta: ["url": urlString])
            return hit
        }
        let perfToken = PerfMonitor.shared.begin(
            isCover ? "bookq.ux.imageCoverLoad" : "bookq.ux.imagePageLoad",
            key: urlString,
            meta: [
                "url": urlString,
                "kind": isCover ? "cover" : "page",
                "purpose": String(describing: request.purpose),
            ])
        let image = await pipeline.load(request)
        PerfMonitor.shared.end(perfToken, meta: [
            "outcome": image == nil ? "failed" : "loaded",
        ])
        return image
    }

    /// True when the cached representation is older than the validation
    /// interval and therefore needs the async load path even though it can
    /// already be used as on-screen pixels.
    func needsRevalidation(for url: URL, purpose: ImageRequest.Purpose? = nil) -> Bool {
        pipeline.cachedImageNeedsRevalidation(for: Self.request(for: url, purpose: purpose))
    }

    /// Byte/decode prefetch compatibility API. The namespace generation lets
    /// a new reader corridor replace stale work instead of competing with it.
    func prefetch(_ urls: [URL], namespace: String = "reader", decode: Bool = true) {
        pipeline.prefetch(
            urls.map { Self.request(for: $0) },
            namespace: namespace,
            decode: decode)
    }

    /// Fire-and-forget compressed-byte warmup used by collection prefetching.
    /// Unlike a namespace corridor this does not replace sibling browse work;
    /// the pipeline's URL/data dedupe keeps repeated prefetch delegate calls cheap.
    func warm(_ url: URL, purpose: ImageRequest.Purpose? = nil) {
        let request = Self.request(for: url, purpose: purpose)
        Task { await pipeline.warm(request) }
    }

    /// Memory + in-flight epoch invalidation. Scoped disk bytes survive by
    /// design; a server/account switch changes scope instead of deleting them.
    func clear() {
        pipeline.clearMemoryAndInFlight()
    }

    /// Perf-harness cold-cache control. Unlike clear(), this also empties the
    /// active scoped compressed-byte cache so cover/reader measurements are
    /// not silently warm from disk.
    func clearForMeasurement() {
        pipeline.clearMemoryInFlightAndScopedDisk()
    }

    /// User-facing cache clear used by Settings. Offline downloads are not
    /// cache and are never touched. The active compressed-byte directory is
    /// emptied in place and the wait lets Settings report the post-clear size.
    func clearMemoryAndDisk() async {
        await pipeline.clearMemoryInFlightAndScopedDiskAndWait()
    }

    /// Active scoped compressed-byte cache usage for Settings.
    func diskUsageBytes() async -> Int64 {
        await pipeline.scopedDiskUsageBytes()
    }
}

/// AsyncImage equivalent that attaches the bearer token.
struct RemoteImageView: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    /// Reader pages opt in: a failed fetch shows a 再読み込み button that
    /// re-runs the load. Grid covers stay badge-only — they sit inside
    /// Buttons, where a nested control can't live.
    var retryable: Bool = false
    var onImageLoaded: ((UIImage) -> Void)? = nil
    /// Optional richer memory-budget context. Nil keeps legacy URL inference.
    var purpose: ImageRequest.Purpose? = nil
    @State private var image: UIImage?
    @State private var failed = false
    /// Bumped by retry() — `.task(id:)` refires and load() runs again.
    @State private var retryTick = 0

    /// Solid dark-gray stand-in rendered while `image == nil`. Keeping the
    /// body a single `Image` (only the UIImage value changes on load) avoids
    /// the if/else view-identity swap that left Buttons inside grid cells
    /// with stale hit-test/accessibility frames.
    private static let placeholderImage: UIImage = {
        let size = CGSize(width: 2, height: 3)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor(white: 0.16, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }()

    /// `.task(id:)` key — `url` alone wouldn't refire on retry().
    private struct LoadKey: Hashable {
        var url: URL?
        var tick: Int
    }

    var body: some View {
        // Read the cache synchronously so a warm image renders on the FIRST
        // pass — an async nil→image swap mid-layout is what left grid-cell
        // Buttons with stale hit-test frames.
        let cached = url.flatMap {
            RemoteImageLoader.shared.image(for: $0, purpose: purpose)
        }
        return Image(uiImage: image ?? cached ?? Self.placeholderImage)
            .resizable()
            .aspectRatio(contentMode: contentMode)
            .overlay {
                // A failed fetch must read differently from an in-flight
                // load: filled orange triangle vs the quiet book glyph.
                Image(systemName: failed
                      ? "exclamationmark.triangle.fill" : "book.closed")
                    .font(failed ? .title3 : .body)
                    .foregroundStyle(failed ? .orange : .secondary)
                    .opacity((image ?? cached) == nil ? 1 : 0)
            }
            // Kept as a separate overlay so the retry Button never shares
            // the status icon's view identity (hit-test stability).
            .overlay(alignment: .bottom) {
                if failed && retryable && (image ?? cached) == nil {
                    Button("再読み込み") { retry() }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.bottom, 8)
                }
            }
            .task(id: LoadKey(url: url, tick: retryTick)) { await load() }
    }

    /// Tap-to-retry for `retryable` pages — clears the failure badge and
    /// refires `.task` so load() fetches again (failures are never cached,
    /// and the loader's inFlight entry is already gone).
    private func retry() {
        failed = false
        retryTick += 1
    }

    private func load() async {
        // A url/tick refire (tier flip, spread regroup, retry) must not
        // inherit the previous attempt's failure badge — show the quiet
        // loading glyph until this fetch resolves.
        failed = false
        // No cover URL = absent thumb (web shows the neutral placeholder);
        // ⚠️ is reserved for a fetch that actually failed.
        guard let url else { return }
        let img = await RemoteImageLoader.shared.load(url, purpose: purpose)
        // `.task(id: url)` cancels this task when the url changes (tier
        // flip, spread regroup). The awaited loader call still returns —
        // without this guard a slow stale fetch would overwrite the newer
        // image (and fire onImageLoaded for the wrong page) permanently.
        guard !Task.isCancelled else { return }
        // Always store into @State — the body is a single stable Image, so
        // this write can't change the view's structure (and thus can't
        // stale a Button's hit-test frame the way the old if/else swap did).
        // Keeping the value also survives a later NSCache eviction.
        image = img
        failed = img == nil
        if let img { onImageLoaded?(img) }
    }
}
