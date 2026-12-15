import Foundation

/// Identity of one image rendition flowing through the media pipeline.
/// The URL already carries server rendition parameters (`?w=`); purpose is
/// kept separately so cover and reader-page decoded memory can have different
/// eviction budgets even when a URL is shared.
struct ImageRequest: Hashable, Sendable {
    enum Purpose: String, Hashable, Sendable {
        case cover
        case pageFast
        case pageFull
    }

    var url: URL
    var purpose: Purpose
    var variantWidth: Int?

    init(url: URL, purpose: Purpose, variantWidth: Int? = nil) {
        self.url = url
        self.purpose = purpose
        self.variantWidth = variantWidth
    }

    var cacheKey: String {
        let width = variantWidth.map(String.init) ?? "auto"
        return "\(purpose.rawValue)|\(width)|\(url.absoluteString)"
    }
}

/// Media-network result. `notModified` is only expected when a validator was
/// supplied, but keeping it explicit avoids conflating validation with a
/// missing/failed image body.
enum ImageFetchResult: Sendable {
    case data(Data, etag: String?)
    case notModified
}
