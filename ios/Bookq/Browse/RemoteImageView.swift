import SwiftUI
import UIKit

/// In-memory image cache + deduplicated fetcher. `AsyncImage` cannot send
/// Authorization headers, so all remote art goes through this loader.
@MainActor
final class RemoteImageLoader: ObservableObject {
    static let shared = RemoteImageLoader()

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]
    var api: BookqAPI?
    /// SW cache-first equivalent: resolve a remote URL to a downloaded
    /// offline file before hitting the network.
    var offlineResolver: ((URL) -> URL?)?
    /// Network fetch seam — tests inject a stub to hold a fetch in-flight.
    var fetcher: ((URL) async throws -> Data)?
    /// Bumped by clear() — an in-flight fetch that outlives a server /
    /// account switch must not write the old scope's image back into the
    /// cache.
    private var cacheEpoch = 0

    init() {
        cache.countLimit = 400
        // A decoded 2560px reader page costs ~150MB+ as RGBA — the old
        // 128MB cap meant full-res pages could never stay cached and
        // every revisit paid a refetch+redecode. 512MB holds a few
        // spreads; NSCache still evicts under real memory pressure.
        cache.totalCostLimit = PerfHarness.shared.enabled ? 384 * 1024 * 1024 : 512 * 1024 * 1024
    }

    /// Queued/active image requests in the currently selected pipeline. The
    /// browse driver uses this as a startup-quiescence gate; it is measurement
    /// instrumentation only and does not alter loading behavior.
    var pendingImageRequests: Int {
        if PerfHarness.shared.optimizedPipeline {
            return OptimizedImageStore.shared.pendingImageRequests
        }
        return inFlight.count
    }

    /// Optimized write-behind cache commits. Stock has no disk tier, so zero
    /// is the correct controlled value there.
    var pendingDiskWrites: Int {
        PerfHarness.shared.optimizedPipeline ? OptimizedImageStore.pendingDiskWriteCount : 0
    }

    func image(for url: URL) -> UIImage? {
        if PerfHarness.shared.optimizedPipeline {
            return OptimizedImageStore.shared.cachedImage(for: url)
        }
        guard let hit = cache.object(forKey: url.absoluteString as NSString) else { return nil }
        return hit
    }

    func load(_ url: URL, priority: Int = 80) async -> UIImage? {
        if PerfHarness.shared.optimizedPipeline {
            return await OptimizedImageStore.shared.load(url, priority: priority)
        }
        if let hit = image(for: url) {
            PerfHarness.shared.count("imageMemoryHits")
            return hit
        }
        if let existing = inFlight[url] { return await existing.value }
        let epoch = cacheEpoch
        let task = Task<UIImage?, Never> { [api, offlineResolver, fetcher] in
            if let local = offlineResolver?(url),
               let img = UIImage(contentsOfFile: local.path) {
                guard self.cacheEpoch == epoch else { return nil }
                let cost = Int(img.size.width * img.size.height * 4)
                PerfHarness.shared.count("imageBytesBound", amount: Double(cost))
                self.cache.setObject(img, forKey: url.absoluteString as NSString, cost: cost)
                return img
            }
            do {
                let data: Data
                if let fetcher {
                    data = try await fetcher(url)
                } else {
                    guard let api else { return nil }
                    data = try await api.imageData(url: url)
                }
                if PerfHarness.shared.enabled {
                    PerfHarness.shared.count("imageNetworkBytes", amount: Double(data.count))
                }
                guard let img = UIImage(data: data, scale: 1) else {
                    PerfHarness.shared.count("imageDecodeFailures")
                    return nil
                }
                guard self.cacheEpoch == epoch else { return nil }
                let cost = Int(img.size.width * img.size.height * 4)
                PerfHarness.shared.count("imageBytesBound", amount: Double(cost))
                self.cache.setObject(img, forKey: url.absoluteString as NSString, cost: cost)
                return img
            } catch {
                PerfHarness.shared.count(error is CancellationError || (error as? URLError)?.code == .cancelled
                                         ? "cancelledRequests" : "networkFailures")
                return nil
            }
        }
        inFlight[url] = task
        let result = await task.value
        inFlight[url] = nil
        return result
    }

    func clear() {
        cacheEpoch += 1
        cache.removeAllObjects()
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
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
    var priority: Int = 80
    var onImageLoaded: ((UIImage) -> Void)? = nil
    @State private var image: UIImage?
    @State private var pinnedURL: URL?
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
        let cached = url.flatMap { RemoteImageLoader.shared.image(for: $0) }
        return Image(uiImage: image ?? cached ?? Self.placeholderImage)
            .resizable()
            .aspectRatio(contentMode: contentMode)
            .overlay {
                if !PerfHarness.shared.enabled {
                    // A failed fetch must read differently from an in-flight
                    // load: filled orange triangle vs the quiet book glyph.
                    Image(systemName: failed
                          ? "exclamationmark.triangle.fill" : "book.closed")
                        .font(failed ? .title3 : .body)
                        .foregroundStyle(failed ? .orange : .secondary)
                        .opacity((image ?? cached) == nil ? 1 : 0)
                }
            }
            // Kept as a separate overlay so the retry Button never shares
            // the status icon's view identity (hit-test stability).
            .overlay(alignment: .bottom) {
                if !PerfHarness.shared.enabled,
                   failed && retryable && (image ?? cached) == nil {
                    Button("再読み込み") { retry() }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.bottom, 8)
                }
            }
            .task(id: LoadKey(url: url, tick: retryTick)) { await load() }
            .onAppear { updatePin(for: url) }
            .onDisappear { releasePin() }
            .onChange(of: url) { _, newURL in updatePin(for: newURL) }
    }

    private func updatePin(for newURL: URL?) {
        ensurePin(for: newURL)
    }

    private func ensurePin(for newURL: URL?) {
        guard PerfHarness.shared.optimizedPipeline, pinnedURL != newURL else { return }
        if let old = pinnedURL { OptimizedImageStore.shared.unpin(old) }
        pinnedURL = newURL
        if let newURL { OptimizedImageStore.shared.pin(newURL) }
    }

    private func releasePin() {
        guard PerfHarness.shared.optimizedPipeline, let old = pinnedURL else { return }
        pinnedURL = nil
        OptimizedImageStore.shared.unpin(old)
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
        // Pin before the first suspension. Otherwise an over-budget completion
        // can evict this visible image in the narrow window before onAppear's
        // pin is installed.
        ensurePin(for: url)
        let img = await RemoteImageLoader.shared.load(url, priority: priority)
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
