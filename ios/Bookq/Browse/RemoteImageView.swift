import ImageIO
import SwiftUI
import UIKit

/// A decoded image travelling across isolation boundaries. `UIImage` is
/// immutable after construction; the decode itself happens in a detached
/// task so the main actor never pays PNG/JPEG decode latency.
private struct DecodedImageBox: @unchecked Sendable {
    let image: UIImage?
}

/// In-memory image cache + deduplicated fetcher.
///
/// Performance contract:
/// - `image(for:maxPixelSize:)` is a synchronous, allocation-free cache hit
///   used while a view lays out — warm images paint on the first frame.
/// - network fetches are shared per URL + rendition key.
/// - image decoding and downsampling (`CGImageSource`) run off the main
///   actor. The old `UIImage(data:)` on the main actor was the single
///   biggest source of scroll hitches in browse and page turns in the
///   reader.
/// - `maxPixelSize` bounds decoded memory for thumbnails while reader pages
///   can keep a full-fidelity decode for zooming.
@MainActor
final class RemoteImageLoader: ObservableObject {
    static let shared = RemoteImageLoader(diskCache: .shared)

    private struct Key: Hashable {
        var url: String
        var maxPixel: Int
    }

    private struct PrefetchItem {
        var url: URL
        var maxPixelSize: Int?
        var priority: TaskPriority
    }

    private let coverCache = NSCache<NSString, UIImage>()
    private let pageCache = NSCache<NSString, UIImage>()
    private let diskCache: RemoteImageDiskCache?
    /// Server + account scope for disk bytes (set by AppModel so account
    /// switches cannot read a previous identity's cached images).
    var diskScopeProvider: (() -> String)?
    private var inFlight: [Key: Task<UIImage?, Never>] = [:]
    /// Test seam: called when a load joins an already in-flight task.
    var joinObserverForTesting: (() -> Void)?
    private var prefetchQueue: [Key: PrefetchItem] = [:]
    private var prefetchOrder: [Key] = []
    private var prefetchQueued: Set<Key> = []
    private var prefetchRunner: Task<Void, Never>?
    private var prefetchGeneration = 0
    /// Test seam: retain detached disk-write tasks so tests can await
    /// them deterministically instead of sleeping. Off in production.
    var trackPendingWritesForTesting = false
    private var pendingDiskWrites: [Task<Void, Never>] = []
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
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?

    init(diskCache: RemoteImageDiskCache? = nil) {
        self.diskCache = diskCache
        coverCache.countLimit = 800
        coverCache.totalCostLimit = 128 * 1024 * 1024
        pageCache.countLimit = 160
        // Separate budgets keep a burst of full-resolution reader pages
        // from evicting the entire browse cover grid.
        pageCache.totalCostLimit = 384 * 1024 * 1024
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.coverCache.removeAllObjects()
                self?.pageCache.removeAllObjects()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    // MARK: - Key helpers

    private func key(_ url: URL, maxPixelSize: Int?) -> Key {
        Key(url: url.absoluteString, maxPixel: maxPixelSize ?? 0)
    }

    /// Cover thumbnails and reader pages live under separate budgets.
    /// Downsampled renditions >= 1024px (reader fast tier, external
    /// display) count as pages.
    private func cache(for maxPixelSize: Int?) -> NSCache<NSString, UIImage> {
        if let maxPixelSize, maxPixelSize < 1024 { return coverCache }
        return pageCache
    }

    private func cacheKey(_ url: URL, maxPixelSize: Int?) -> NSString {
        "\(url.absoluteString)|\(maxPixelSize ?? 0)" as NSString
    }

    /// Synchronous cache lookup. Non-nil means the image is decoded and
    /// ready to hand to the render server right now.
    func image(for url: URL, maxPixelSize: Int? = nil) -> UIImage? {
        cache(for: maxPixelSize).object(
            forKey: cacheKey(url, maxPixelSize: maxPixelSize))
    }

    /// Backwards-compatible default load (full decode, no downsampling).
    func load(_ url: URL) async -> UIImage? {
        await load(url, maxPixelSize: nil, priority: .userInitiated)
    }

    /// Load + decode `url`, deduplicating concurrent requests for the same
    /// URL and rendition. `maxPixelSize` downscales at decode time; pass
    /// `nil` for full-fidelity reader pages.
    func load(_ url: URL,
              maxPixelSize: Int?,
              priority: TaskPriority = .userInitiated) async -> UIImage? {
        let cacheKey = cacheKey(url, maxPixelSize: maxPixelSize)
        if let hit = cache(for: maxPixelSize).object(forKey: cacheKey) {
            return hit
        }

        let key = key(url, maxPixelSize: maxPixelSize)
        if let existing = inFlight[key] {
            // Join the existing fetch instead of cancelling and restarting:
            // the old task may already hold transferred bytes, and Swift
            // escalates an awaited task's priority for the foreground waiter.
            joinObserverForTesting?()
            return await existing.value
        }

        let epoch = cacheEpoch
        let api = self.api
        let offlineResolver = self.offlineResolver
        let fetcher = self.fetcher
        let maxPixel = maxPixelSize
        let diskCache = self.diskCache
        let diskScope = diskScopeProvider?() ?? "default"
        let diskURL = diskCache?.fileURL(for: url, scope: diskScope)
        // Capture the clear generation with the memory epoch before the fetch
        // starts: a clearAllCaches() that happens mid-fetch must reject both
        // the memory store and the detached disk write.
        let writeGeneration = diskCache?.clearGenerationValue

        let task = Task<UIImage?, Never>(priority: priority) { [weak self] in
            if let local = offlineResolver?(url) {
                let box = await Self.decodeFile(at: local, maxPixelSize: maxPixel)
                guard let image = box.image else { return nil }
                return await MainActor.run {
                    self?.store(image, forKey: cacheKey,
                                maxPixelSize: maxPixel, epoch: epoch)
                }
            }
            // Persistent compressed-byte cache: read/decode off-main
            // before touching the network. Missing or corrupt files fall
            // through to a fetch.
            if let diskCache, let diskURL {
                let box = await Self.decodeFile(at: diskURL, maxPixelSize: maxPixel)
                if let image = box.image {
                    Task.detached(priority: .utility) {
                        await diskCache.touch(diskURL)
                    }
                    return await MainActor.run {
                        self?.store(image, forKey: cacheKey,
                                    maxPixelSize: maxPixel, epoch: epoch)
                    }
                }
            }
            do {
                let data: Data
                if let fetcher {
                    data = try await fetcher(url)
                } else {
                    guard let api else { return nil }
                    data = try await api.imageData(url: url)
                }
                let box = await Self.decodeData(data, maxPixelSize: maxPixel)
                guard let image = box.image else { return nil }
                let stored = await MainActor.run {
                    self?.store(image, forKey: cacheKey,
                                maxPixelSize: maxPixel, epoch: epoch)
                }
                // Fire-and-forget disk write: showing the image must not
                // wait on file I/O.
                if stored != nil, let diskCache, let diskURL {
                    let writeTask = Task.detached(priority: .utility) {
                        await diskCache.write(
                            data, to: diskURL,
                            expectedClearGeneration: writeGeneration)
                    }
                    if let self, self.trackPendingWritesForTesting {
                        self.pendingDiskWrites.append(writeTask)
                    }
                }
                return stored
            } catch {
                return nil
            }
        }
        inFlight[key] = task
        let result = await task.value
        if inFlight[key] == task { inFlight[key] = nil }
        return result
    }

    private func store(_ image: UIImage, forKey key: NSString,
                       maxPixelSize: Int?, epoch: Int) -> UIImage? {
        guard cacheEpoch == epoch else { return nil }
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let cost = Int(max(pixelW * pixelH * 4, 1))
        cache(for: maxPixelSize).setObject(image, forKey: key, cost: cost)
        return image
    }

    /// Warm the cache for cells just outside the viewport / pages ahead.
    ///
    /// Prefetches run through ONE serial low-priority runner with a short
    /// coalescing delay, so a burst of offscreen decodes can never compete
    /// with the visible image decode or saturate background CPU. Visible
    /// `load` calls share the same in-flight table and jump ahead because
    /// this runner processes one item at a time.
    ///
    /// `replace`: drop older queued prefetches (reader page jumps) —
    /// browse prefetch calls append instead since UIKit delivers them
    /// incrementally while scrolling.
    func prefetch(_ urls: [URL],
                  maxPixelSize: Int? = nil,
                  priority: TaskPriority = .utility,
                  replace: Bool = false) {
        if replace {
            prefetchGeneration += 1
            prefetchQueue.removeAll()
            prefetchOrder.removeAll()
            prefetchQueued.removeAll()
            prefetchRunner?.cancel()
            prefetchRunner = nil
        }
        var seen = Set<Key>()
        for url in urls {
            let key = key(url, maxPixelSize: maxPixelSize)
            guard seen.insert(key).inserted else { continue }
            if cache(for: maxPixelSize).object(
                forKey: cacheKey(url, maxPixelSize: maxPixelSize)) != nil {
                continue
            }
            if inFlight[key] != nil || prefetchQueued.contains(key) { continue }
            prefetchQueued.insert(key)
            prefetchOrder.append(key)
            prefetchQueue[key] = PrefetchItem(
                url: url, maxPixelSize: maxPixelSize, priority: priority)
        }
        // Cap the queue so fast scrolling through hundreds of cells cannot
        // accumulate work for items that are already off-screen.
        let cap = 24
        if prefetchOrder.count > cap {
            let excess = prefetchOrder.count - cap
            for key in prefetchOrder.prefix(excess) {
                prefetchQueued.remove(key)
                prefetchQueue.removeValue(forKey: key)
            }
            prefetchOrder.removeFirst(excess)
        }
        startPrefetchRunnerIfNeeded()
    }

    private func startPrefetchRunnerIfNeeded() {
        guard prefetchRunner == nil, !prefetchOrder.isEmpty else { return }
        let generation = prefetchGeneration
        prefetchRunner = Task<Void, Never>(priority: .utility) { [weak self] in
            // Let a visible load (e.g. the page the user just turned to)
            // enqueue/decode first; if it warms the cache meanwhile the
            // prefetch loop skips the entry.
            try? await Task.sleep(nanoseconds: 50_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                guard let item = self.dequeuePrefetchItem() else { break }
                _ = await self.load(item.url,
                                    maxPixelSize: item.maxPixelSize,
                                    priority: item.priority)
            }
            await MainActor.run {
                guard let self else { return }
                if self.prefetchGeneration == generation {
                    self.prefetchRunner = nil
                }
            }
        }
    }

    private func dequeuePrefetchItem() -> PrefetchItem? {
        while let key = prefetchOrder.first {
            prefetchOrder.removeFirst()
            prefetchQueued.remove(key)
            guard let item = prefetchQueue.removeValue(forKey: key) else { continue }
            if cache(for: item.maxPixelSize).object(
                forKey: cacheKey(item.url, maxPixelSize: item.maxPixelSize)) != nil {
                continue
            }
            if inFlight[key] != nil { continue }
            return item
        }
        return nil
    }

    /// Clear memory + in-flight work. Disk bytes are intentionally kept
    /// across server-reconfigure (they are scope-partitioned) and launches.
    func clear() {
        cacheEpoch += 1
        prefetchGeneration += 1
        coverCache.removeAllObjects()
        pageCache.removeAllObjects()
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
        prefetchQueue.removeAll()
        prefetchOrder.removeAll()
        prefetchQueued.removeAll()
        prefetchRunner?.cancel()
        prefetchRunner = nil
    }

    /// User-invoked "画像キャッシュをクリア": memory now, disk asynchronously.
    func clearAllCaches() async {
        clear()
        await diskCache?.removeAll()
    }

    /// Test-only: await in-flight prefetch and tracked disk writes.
    func flushPendingWorkForTesting() async {
        while let runner = prefetchRunner {
            await runner.value
        }
        while !pendingDiskWrites.isEmpty {
            let tasks = pendingDiskWrites
            pendingDiskWrites = []
            for task in tasks { await task.value }
        }
    }

    // MARK: - Off-main decoding

    private nonisolated static func decodeData(_ data: Data,
                                               maxPixelSize: Int?) async -> DecodedImageBox {
        await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                DecodedImageBox(image: decodeSync(data, maxPixelSize: maxPixelSize))
            }
        }.value
    }

    private nonisolated static func decodeFile(at url: URL,
                                               maxPixelSize: Int?) async -> DecodedImageBox {
        await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe)
                else { return DecodedImageBox(image: nil) }
                return DecodedImageBox(image: decodeSync(data, maxPixelSize: maxPixelSize))
            }
        }.value
    }

    /// Decode using ImageIO. `kCGImageSourceShouldCacheImmediately` forces
    /// the bitmap decode to finish on this background thread; the
    /// thumbnail path downscales without materializing a larger bitmap
    /// and applies EXIF orientation (`WithTransform`).
    ///
    /// A full-fidelity request (`maxPixelSize == nil`) also uses the
    /// transform-aware thumbnail path capped at the source's original
    /// long edge: `CGImageSourceCreateImageAtIndex` returns raw pixels
    /// and silently drops EXIF orientation, which made full-quality
    /// reader pages rotate 90° when they replaced the fast rendition.
    nonisolated static func decodeSync(_ data: Data,
                                       maxPixelSize: Int?) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(
            data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(
            source, 0, nil) as? [CFString: Any]
        let pixelWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let pixelHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        let exifOrientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?
            .uint32Value ?? 1

        let requestedMax: Int?
        if let maxPixelSize, maxPixelSize > 0 {
            requestedMax = maxPixelSize
        } else if let pixelWidth, let pixelHeight,
                  pixelWidth > 0, pixelHeight > 0 {
            requestedMax = max(pixelWidth, pixelHeight)
        } else {
            requestedMax = nil
        }

        let cgImage: CGImage?
        let imageOrientation: UIImage.Orientation
        if let requestedMax {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: requestedMax,
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(
                source, 0, thumbOptions as CFDictionary)
            imageOrientation = .up
        } else {
            let imageOptions: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
            ]
            cgImage = CGImageSourceCreateImageAtIndex(
                source, 0, imageOptions as CFDictionary)
            imageOrientation = Self.uiOrientation(exif: exifOrientation)
        }
        guard let cgImage else { return UIImage(data: data) }
        return UIImage(cgImage: cgImage, scale: 1,
                       orientation: imageOrientation)
    }

    /// EXIF orientation 1...8 → UIImage.Orientation, used only on the
    /// property-less fallback decode path.
    nonisolated static func uiOrientation(exif: UInt32) -> UIImage.Orientation {
        switch exif {
        case 2: return .upMirrored
        case 3: return .down
        case 4: return .downMirrored
        case 5: return .leftMirrored
        case 6: return .right
        case 7: return .rightMirrored
        case 8: return .left
        default: return .up
        }
    }

    /// Pixel budget for a view of `pointSize` on a screen with `scale`.
    /// Rounded up to the next 64px so small layout jitter does not thrash
    /// the rendition cache.
    nonisolated static func pixelSize(for pointSize: CGSize, scale: CGFloat) -> Int {
        let longest = max(pointSize.width, pointSize.height) * max(scale, 1)
        let rounded = Int(longest.rounded(.up))
        return max(64, ((rounded + 63) / 64) * 64)
    }
}

/// AsyncImage equivalent that attaches the bearer token, decodes off the
/// main actor, and renders warm images synchronously on the first pass.
struct RemoteImageView: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    /// Optional decode-time downsampling cap (longest edge, pixels). nil
    /// keeps full fidelity (reader pages / external display).
    var maxPixelSize: Int? = nil
    /// Reader pages opt in: a failed fetch shows a 再読み込み button that
    /// re-runs the load. Grid covers stay badge-only — they sit inside
    /// Buttons, where a nested control can't live.
    var retryable: Bool = false
    var onImageLoaded: ((UIImage) -> Void)? = nil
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
            UIColor(white: 0.13, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }()

    /// `.task(id:)` key — url alone wouldn't refire on retry().
    private struct LoadKey: Hashable {
        var url: URL?
        var maxPixelSize: Int?
        var tick: Int
    }

    var body: some View {
        // Read the cache synchronously so a warm image renders on the FIRST
        // pass — an async nil→image swap mid-layout is what left grid-cell
        // Buttons with stale hit-test frames.
        let cached = url.flatMap {
            RemoteImageLoader.shared.image(for: $0, maxPixelSize: maxPixelSize)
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
            .task(id: LoadKey(url: url, maxPixelSize: maxPixelSize,
                              tick: retryTick)) { await load() }
    }

    /// Tap-to-retry for `retryable` pages — clears the failure badge and
    /// refires `.task` so load() fetches again (failures are never cached,
    /// and the loader's inFlight entry is already gone).
    private func retry() {
        failed = false
        retryTick += 1
    }

    private func load() async {
        failed = false
        guard let url else { return }
        let img = await RemoteImageLoader.shared.load(
            url, maxPixelSize: maxPixelSize)
        guard !Task.isCancelled else { return }
        image = img
        failed = img == nil
        if let img { onImageLoaded?(img) }
    }
}
