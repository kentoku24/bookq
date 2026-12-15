import Foundation
import UIKit

/// Prepared-image memory cache. Compressed bytes belong to ImageDiskCache;
/// this store holds only display-ready UIImages and therefore uses decoded
/// pixel bytes as cost. Covers and pages have separate budgets so large
/// reader pages cannot silently evict every browse cover.
final class ImageMemoryCache: @unchecked Sendable {
    private let lock = NSLock()
    private let coverCache = NSCache<NSString, UIImage>()
    private let pageCache = NSCache<NSString, UIImage>()
    private var keysByURL: [String: Set<String>] = [:]

    init(coverCostLimit: Int = 96 * 1024 * 1024,
         pageCostLimit: Int = 320 * 1024 * 1024) {
        coverCache.countLimit = 1200
        coverCache.totalCostLimit = coverCostLimit
        pageCache.countLimit = 32
        pageCache.totalCostLimit = pageCostLimit
    }

    private func cache(for purpose: ImageRequest.Purpose) -> NSCache<NSString, UIImage> {
        purpose == .cover ? coverCache : pageCache
    }

    private func cost(of image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.width * cg.height * 4)
        }
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(1, w * h * 4)
    }

    func image(forKey key: String, purpose: ImageRequest.Purpose) -> UIImage? {
        lock.lock()
        defer { lock.unlock() }
        return cache(for: purpose).object(forKey: key as NSString)
    }

    func set(_ image: UIImage,
             forKey key: String,
             url: URL,
             purpose: ImageRequest.Purpose) {
        lock.lock()
        defer { lock.unlock() }
        cache(for: purpose).setObject(
            image, forKey: key as NSString, cost: cost(of: image))
        keysByURL[url.absoluteString, default: []].insert(key)
    }

    /// Revalidated/changed bytes invalidate every rendition derived from the
    /// URL. NSCache does not enumerate keys, so the small reverse index is
    /// maintained on insertion; stale index entries are harmless no-ops.
    func removeAll(forURL url: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard let keys = keysByURL.removeValue(forKey: url.absoluteString) else { return }
        for key in keys {
            coverCache.removeObject(forKey: key as NSString)
            pageCache.removeObject(forKey: key as NSString)
        }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        coverCache.removeAllObjects()
        pageCache.removeAllObjects()
        keysByURL.removeAll()
    }
}
