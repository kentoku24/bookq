import Foundation

// Rules for the app's image caches that need neither UIKit nor the file
// system: which memory budget an image draws from. `ImagePipeline` (app
// target) applies them.

/// Which decoded-image memory budget an image URL draws from. Kept apart
/// so a few full-screen page bitmaps can never evict every cover in the
/// library grid.
public enum ImageCacheClass: Sendable, Equatable {
    /// Covers and page-list thumbnails (`/thumb/…`, `/api/v1/thumb-sprite`).
    case thumbnail
    /// Reader pages (`/view/…`, `/image/…`) and anything unrecognised.
    case page

    /// The class of an image URL's (decoded) path. The first segment that
    /// names an image route decides, so a folder called `thumb` inside a
    /// page path (`/view/thumb/1.png`) stays a page, and a server mounted
    /// under a path prefix (`/bookq/thumb/…`) still classifies.
    public static func of(path: String) -> ImageCacheClass {
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch segment {
            case "thumb", "thumb-sprite": return .thumbnail
            case "view", "image": return .page
            default: continue
            }
        }
        return .page
    }
}

/// How the decoded-image memory limit is shared between the classes.
public enum ImageMemoryBudget {
    /// Thumbnails get a quarter of `total` (≈ 96 MB of a 384 MB limit —
    /// a hundred-odd grid covers), pages the rest (the reader's prefetch
    /// window plus the visible spread). Each side is at least 1 byte so a
    /// tiny test limit still yields two working caches.
    public static func split(total: Int) -> (thumbnails: Int, pages: Int) {
        let total = max(total, 2)
        let thumbnails = max(total / 4, 1)
        return (thumbnails, max(total - thumbnails, 1))
    }
}
