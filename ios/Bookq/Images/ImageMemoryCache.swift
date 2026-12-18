import BookqCore
import Foundation
import os

/// Decoded bitmaps keyed by URL + target, plus a small per-URL index of
/// which targets are cached so a request can be served by a larger
/// decode of the same page.
///
/// Two budgets (`ImageMemoryBudget`): thumbnails (covers, page-list
/// thumbnails) and pages, each in its own `NSCache`, so a few full-screen
/// pages can never evict the library grid's covers. A URL always maps to
/// the same side (`ImageCacheClass`), so every lookup reads one cache.
///
/// NSCache is thread-safe; the index has its own lock — hence
/// `@unchecked Sendable`.
final class ImageMemoryCache: @unchecked Sendable {
    private final class Entry {
        let image: DecodedImage
        init(_ image: DecodedImage) { self.image = image }
    }

    /// Bounds the index; past this many URLs it is simply reset (lookups
    /// then fall back to exact keys until it refills).
    private static let maxIndexedURLs = 4096
    private static let maxVariantsPerURL = 6

    private let thumbnails = NSCache<NSString, Entry>()
    private let pages = NSCache<NSString, Entry>()
    private let variants = OSAllocatedUnfairLock<[String: [ImageRequest.Target]]>(initialState: [:])

    /// `costLimit` is the whole budget in bytes; it is split between
    /// thumbnails and pages by `ImageMemoryBudget.split`.
    init(costLimit: Int) {
        let budget = ImageMemoryBudget.split(total: costLimit)
        thumbnails.totalCostLimit = budget.thumbnails
        pages.totalCostLimit = budget.pages
    }

    private func cache(for url: URL) -> NSCache<NSString, Entry> {
        ImageCacheClass.of(path: url.path) == .thumbnail ? thumbnails : pages
    }

    private static func key(_ urlKey: String, _ target: ImageRequest.Target) -> NSString {
        // A space never appears in an absoluteString, so the join is unambiguous.
        switch target {
        case .fit(let width, let height): return "\(urlKey) fit:\(width)x\(height)" as NSString
        case .original: return "\(urlKey) original" as NSString
        }
    }

    func insert(_ image: DecodedImage, for request: ImageRequest) {
        let urlKey = request.url.absoluteString
        let px = image.pixelSize
        let cost = max(Int(px.width * px.height * 4), 1)
        cache(for: request.url).setObject(
            Entry(image), forKey: Self.key(urlKey, request.target), cost: cost)
        let target = request.target
        variants.withLock { index in
            if index[urlKey] == nil, index.count >= Self.maxIndexedURLs {
                index.removeAll(keepingCapacity: true)
            }
            var list = index[urlKey] ?? []
            list.removeAll { $0 == target }
            list.append(target)
            if list.count > Self.maxVariantsPerURL {
                list.removeFirst(list.count - Self.maxVariantsPerURL)
            }
            index[urlKey] = list
        }
    }

    /// Exact hit, else the smallest cached decode of the same URL that
    /// still covers the request.
    func covering(_ request: ImageRequest) -> DecodedImage? {
        let urlKey = request.url.absoluteString
        let cache = cache(for: request.url)
        if let exact = cache.object(forKey: Self.key(urlKey, request.target)) {
            return exact.image
        }
        var best: DecodedImage?
        for target in targets(for: urlKey) where target != request.target {
            guard let entry = cache.object(forKey: Self.key(urlKey, target)),
                  entry.image.covers(request.target) else { continue }
            if let current = best, Self.area(current) <= Self.area(entry.image) { continue }
            best = entry.image
        }
        return best
    }

    /// The most detailed cached decode of `url`, at any target.
    func largest(for url: URL) -> DecodedImage? {
        let urlKey = url.absoluteString
        let cache = cache(for: url)
        var best: DecodedImage?
        for target in targets(for: urlKey) {
            guard let entry = cache.object(forKey: Self.key(urlKey, target)) else { continue }
            if let current = best, Self.area(current) >= Self.area(entry.image) { continue }
            best = entry.image
        }
        return best
    }

    func removeAll() {
        thumbnails.removeAllObjects()
        pages.removeAllObjects()
        variants.withLock { $0.removeAll() }
    }

    private func targets(for urlKey: String) -> [ImageRequest.Target] {
        variants.withLock { $0[urlKey] ?? [] }
    }

    private static func area(_ image: DecodedImage) -> CGFloat {
        let px = image.pixelSize
        return px.width * px.height
    }
}
