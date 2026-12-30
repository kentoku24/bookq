import BookqCore
import Foundation
import os

/// Decoded bitmaps keyed by URL + target + paper, plus a small per-URL
/// index of which of them are cached so a request can be served by a larger
/// decode of the same page on the same paper.
///
/// Two budgets (`ImageMemoryBudget`): thumbnails (covers, page-list
/// thumbnails) and pages, each in its own `NSCache`, so a few full-screen
/// pages can never evict the library grid's covers. A URL always maps to
/// the same side (`ImageCacheClass`), so every lookup reads one cache.
///
/// A second small index lists, per page (`ImagePageKey`), the URLs with
/// decodes in memory, so a reader page can borrow the page list's
/// thumbnail of itself while its own bytes load.
///
/// Every entry records the version of its URL's bytes it was decoded
/// from. `invalidate(_:)` — the server replaced the bytes — bumps the
/// version and drops the URL's entries. A decode of the old bytes that
/// finishes afterwards is refused by `insert`, and an old entry the
/// bounded index lost track of fails the version check on lookup, so a
/// late decode can never overwrite or outlive the newer bytes.
///
/// NSCache is thread-safe on its own; the index and the versions sit
/// behind one lock, held across each check-and-insert and each
/// bump-and-remove so the two can never interleave — hence
/// `@unchecked Sendable`.
final class ImageMemoryCache: @unchecked Sendable {
    private final class Entry {
        let image: DecodedImage
        let version: UInt64
        init(_ image: DecodedImage, version: UInt64) {
            self.image = image
            self.version = version
        }
    }

    /// One decode of a URL.
    private struct Variant: Equatable {
        var target: ImageRequest.Target
        var tone: Tone
    }

    private struct Index {
        var variants: [String: [Variant]] = [:]
        /// Per-URL byte version; absent = 0. Only URLs whose bytes were
        /// replaced get an entry, and none is ever reset (not even by
        /// `removeAll`): a reset could let a decode that started before
        /// the replacement match again.
        var versions: [String: UInt64] = [:]
        /// URLs decoded into memory, per page they show (`ImagePageKey`):
        /// where a page's other renditions — the page list's and the
        /// scrubber's thumbnails — can be found. A URL listed here may
        /// have been evicted since; lookups go through the caches.
        var renditions: [ImagePageKey: [URL]] = [:]
    }

    /// Bounds the index; past this many URLs it is simply reset (lookups
    /// then fall back to exact keys until it refills).
    private static let maxIndexedURLs = 4096
    private static let maxVariantsPerURL = 6
    /// `/view`, `/image` and the three thumbnail widths, with room to spare.
    private static let maxRenditionsPerPage = 6

    private let thumbnails = NSCache<NSString, Entry>()
    private let pages = NSCache<NSString, Entry>()
    private let index = OSAllocatedUnfairLock(initialState: Index())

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

    private static func key(_ urlKey: String, _ variant: Variant) -> NSString {
        // A space never appears in an absoluteString, so the join is unambiguous.
        let level = variant.tone.level
        switch variant.target {
        case .fit(let width, let height):
            return "\(urlKey) fit:\(width)x\(height) \(level)" as NSString
        case .original: return "\(urlKey) original \(level)" as NSString
        case .exact(let width, let height, let crop):
            return "\(urlKey) exact:\(width)x\(height) \(key(crop)) \(level)" as NSString
        case .piece(let piece, let width):
            return "\(urlKey) piece:\(piece.index)/\(piece.count)x\(width) \(key(piece.crop)) \(level)"
                as NSString
        }
    }

    private static func key(_ crop: PageCrop) -> String {
        "\(crop.x),\(crop.y),\(crop.width),\(crop.height)"
    }

    /// The version of `url`'s bytes now. Take it *before* reading the
    /// bytes: a replacement landing in between then makes the decode's
    /// insert fail, instead of an old decode passing as new.
    func version(for url: URL) -> UInt64 {
        let urlKey = url.absoluteString
        return index.withLock { $0.versions[urlKey] ?? 0 }
    }

    /// Stores `image`, decoded from bytes at `version`. Returns false and
    /// stores nothing when the URL's bytes were replaced since.
    @discardableResult
    func insert(_ image: DecodedImage, for request: ImageRequest, version: UInt64) -> Bool {
        let urlKey = request.url.absoluteString
        let variant = Variant(target: request.target, tone: request.tone)
        let key = Self.key(urlKey, variant)
        let px = image.pixelSize
        let cost = max(Int(px.width * px.height * 4), 1)
        let cache = cache(for: request.url)
        let entry = Entry(image, version: version)
        let url = request.url
        let page = ImagePageKey(url: url)
        return index.withLockUnchecked { state -> Bool in
            guard (state.versions[urlKey] ?? 0) == version else { return false }
            cache.setObject(entry, forKey: key, cost: cost)
            if state.variants[urlKey] == nil, state.variants.count >= Self.maxIndexedURLs {
                state.variants.removeAll(keepingCapacity: true)
            }
            var list = state.variants[urlKey] ?? []
            list.removeAll { $0 == variant }
            list.append(variant)
            if list.count > Self.maxVariantsPerURL {
                list.removeFirst(list.count - Self.maxVariantsPerURL)
            }
            state.variants[urlKey] = list
            if let page {
                if state.renditions[page] == nil, state.renditions.count >= Self.maxIndexedURLs {
                    state.renditions.removeAll(keepingCapacity: true)
                }
                var urls = state.renditions[page] ?? []
                if !urls.contains(where: { $0.absoluteString == urlKey }) {
                    urls.append(url)
                    if urls.count > Self.maxRenditionsPerPage {
                        urls.removeFirst(urls.count - Self.maxRenditionsPerPage)
                    }
                    state.renditions[page] = urls
                }
            }
            return true
        }
    }

    /// `url`'s bytes were replaced: every decode of the old bytes goes,
    /// and decodes of them still in flight will not be stored.
    func invalidate(_ url: URL) {
        let urlKey = url.absoluteString
        let cache = cache(for: url)
        index.withLockUnchecked { state in
            state.versions[urlKey, default: 0] &+= 1
            for variant in state.variants.removeValue(forKey: urlKey) ?? [] {
                cache.removeObject(forKey: Self.key(urlKey, variant))
            }
        }
    }

    func remove(_ request: ImageRequest) {
        cache(for: request.url).removeObject(
            forKey: Self.key(request.url.absoluteString,
                             Variant(target: request.target, tone: request.tone)))
    }

    /// Exact hit, else the smallest cached decode of the same URL (and the
    /// same part of the page) on the same paper that still covers the
    /// request.
    func covering(_ request: ImageRequest) -> DecodedImage? {
        let urlKey = request.url.absoluteString
        let cache = cache(for: request.url)
        let wanted = Variant(target: request.target, tone: request.tone)
        let (variants, version) = lookupState(urlKey, on: request.tone)
        if let exact = cache.object(forKey: Self.key(urlKey, wanted)),
           exact.version == version {
            return exact.image
        }
        var best: DecodedImage?
        for variant in variants
        where variant != wanted && variant.target.piece == wanted.target.piece {
            guard let entry = cache.object(forKey: Self.key(urlKey, variant)),
                  entry.version == version,
                  entry.image.covers(request.target) else { continue }
            if let current = best, Self.area(current) <= Self.area(entry.image) { continue }
            best = entry.image
        }
        return best
    }

    /// The most detailed cached decode of `url`'s whole page on `tone`, at
    /// any target.
    func largest(for url: URL, on tone: Tone = .white) -> DecodedImage? {
        decodes(of: url, on: tone).filter { $0.crop == .whole }
            .max { Self.area($0) < Self.area($1) }
    }

    /// The most detailed cached decode of `request`'s page on its paper; one
    /// that shows all of the part asked for goes before one that does not.
    func standIn(for request: ImageRequest) -> DecodedImage? {
        let wanted = request.target.crop
        let all = decodes(of: request.url, on: request.tone)
        let fitting = all.filter { $0.crop.contains(wanted) }
        return (fitting.isEmpty ? all : fitting).max { Self.area($0) < Self.area($1) }
    }

    /// Every cached decode of `url`'s page on `tone`, but for pieces of it.
    private func decodes(of url: URL, on tone: Tone) -> [DecodedImage] {
        let urlKey = url.absoluteString
        let cache = cache(for: url)
        let (variants, version) = lookupState(urlKey, on: tone)
        return variants.filter { $0.target.piece == nil }.compactMap { variant in
            guard let entry = cache.object(forKey: Self.key(urlKey, variant)),
                  entry.version == version else { return nil }
            return entry.image
        }
    }

    /// The most detailed decode in memory of another URL that shows the
    /// same page as `url` (`ImagePageKey`) — for a reader page, the
    /// thumbnail the page list or the scrubber just drew. nil when there
    /// is none; `url`'s own decodes are `largest(for:)`'s.
    func largestOtherRendition(ofPage url: URL, on tone: Tone = .white) -> DecodedImage? {
        guard let page = ImagePageKey(url: url) else { return nil }
        let urlKey = url.absoluteString
        let others = index.withLock { $0.renditions[page] ?? [] }
            .filter { $0.absoluteString != urlKey }
        var best: DecodedImage?
        for other in others {
            guard let image = largest(for: other, on: tone) else { continue }
            if let current = best, Self.area(current) >= Self.area(image) { continue }
            best = image
        }
        return best
    }

    /// Drops every decode (memory warning, scope change). Versions stay.
    func removeAll() {
        thumbnails.removeAllObjects()
        pages.removeAllObjects()
        index.withLock {
            $0.variants.removeAll()
            $0.renditions.removeAll()
        }
    }

    private func lookupState(_ urlKey: String, on tone: Tone) -> ([Variant], UInt64) {
        let (variants, version) = index.withLock {
            ($0.variants[urlKey] ?? [], $0.versions[urlKey] ?? 0)
        }
        return (variants.filter { $0.tone == tone }, version)
    }

    private static func area(_ image: DecodedImage) -> CGFloat {
        let px = image.pixelSize
        return px.width * px.height
    }
}
