import Foundation
import UIKit

/// Prepared image plus the byte-validation provenance that produced it.
/// The image itself remains display-ready memory only; ETag/fetch time let
/// the pipeline revalidate long-lived memory hits without consulting disk.
final class ImageMemoryEntry: NSObject, @unchecked Sendable {
    let image: UIImage
    let etag: String?
    let fetchedAt: Date?

    init(image: UIImage, etag: String?, fetchedAt: Date?) {
        self.image = image
        self.etag = etag
        self.fetchedAt = fetchedAt
    }
}

/// Prepared-image memory cache. Compressed bytes belong to ImageDiskCache;
/// this store holds only display-ready UIImages and therefore uses decoded
/// pixel bytes as cost. Covers and pages have separate budgets so large
/// reader pages cannot silently evict every browse cover.
final class ImageMemoryCache: @unchecked Sendable {
    private let lock = NSLock()
    private let coverCache = NSCache<NSString, ImageMemoryEntry>()
    private let pageCache = NSCache<NSString, ImageMemoryEntry>()
    private var keysByURL: [String: Set<String>] = [:]

    init(coverCostLimit: Int = 96 * 1024 * 1024,
         pageCostLimit: Int = 320 * 1024 * 1024) {
        coverCache.countLimit = 1200
        coverCache.totalCostLimit = coverCostLimit
        pageCache.countLimit = 32
        pageCache.totalCostLimit = pageCostLimit
    }

    private func cache(for purpose: ImageRequest.Purpose) -> NSCache<NSString, ImageMemoryEntry> {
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

    func entry(forKey key: String, purpose: ImageRequest.Purpose) -> ImageMemoryEntry? {
        lock.lock()
        defer { lock.unlock() }
        return cache(for: purpose).object(forKey: key as NSString)
    }

    func image(forKey key: String, purpose: ImageRequest.Purpose) -> UIImage? {
        entry(forKey: key, purpose: purpose)?.image
    }

    func set(_ image: UIImage,
             forKey key: String,
             url: URL,
             purpose: ImageRequest.Purpose,
             etag: String? = nil,
             fetchedAt: Date? = nil) {
        lock.lock()
        defer { lock.unlock() }
        cache(for: purpose).setObject(
            ImageMemoryEntry(image: image, etag: etag, fetchedAt: fetchedAt),
            forKey: key as NSString,
            cost: cost(of: image))
        keysByURL[url.absoluteString, default: []].insert(key)
    }

    /// Move validation freshness forward after a 304 without replacing the
    /// prepared bitmap. Both rendition buckets are updated because the reverse
    /// index is URL-scoped rather than purpose-scoped.
    func markValidated(forURL url: URL, at date: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard let keys = keysByURL[url.absoluteString] else { return }
        for key in keys {
            markValidated(in: coverCache, key: key, at: date)
            markValidated(in: pageCache, key: key, at: date)
        }
    }

    private func markValidated(in cache: NSCache<NSString, ImageMemoryEntry>,
                               key: String,
                               at date: Date) {
        guard let old = cache.object(forKey: key as NSString) else { return }
        cache.setObject(
            ImageMemoryEntry(image: old.image, etag: old.etag, fetchedAt: date),
            forKey: key as NSString,
            cost: cost(of: old.image))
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
