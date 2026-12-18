import Foundation

// Rules for the app's image caches that need neither UIKit nor the file
// system: which memory budget an image draws from, when cached bytes are
// re-checked with the server, and how long to stay quiet after the server
// could not be reached. `ImagePipeline` (app target) applies them.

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

/// When bytes in the disk cache are re-checked with the server
/// (`If-None-Match`). The check runs in the background; the cached bytes
/// are shown meanwhile.
public struct ImageRevalidationPolicy: Sendable, Equatable {
    /// Age after which validated bytes are checked again.
    public var interval: TimeInterval
    /// A validation stamp more than this far in the future means the
    /// device clock moved back; such bytes are checked now instead of
    /// being trusted until the clock catches up.
    public var futureSlack: TimeInterval

    public init(interval: TimeInterval = 24 * 60 * 60, futureSlack: TimeInterval = 5 * 60) {
        self.interval = interval
        self.futureSlack = futureSlack
    }

    /// Whether bytes stored with `etag`, last validated at `validatedAt`,
    /// need a conditional request at `now`. Without an ETag there is
    /// nothing to send, so such bytes are never re-checked (the server
    /// sends one on every `/image`, `/view` and `/thumb` 200). A missing
    /// stamp means "never validated" and is due at once.
    public func needsRevalidation(etag: String?, validatedAt: Date?, now: Date) -> Bool {
        guard let etag, !etag.isEmpty else { return false }
        guard let validatedAt else { return true }
        let age = now.timeIntervalSince(validatedAt)
        if age < -futureSlack { return true }
        return age >= interval
    }
}

/// How a revalidation that did not come back 200/304 is treated.
public enum RevalidationFailure: Sendable, Equatable {
    /// No answer about this image: the network is down, a proxy-band or
    /// server error, auth was refused, or the client was rate-limited.
    /// Every other image would fail the same way, so all revalidation
    /// pauses (`RevalidationBackoff`).
    case unreachable
    /// The server answered about this image (404, 410, …). The cached
    /// bytes stay, and this image is not asked about again until the
    /// next interval — retrying sooner would get the same answer.
    case answered

    /// Classifies an HTTP status other than 200/304.
    public static func classify(status: Int) -> RevalidationFailure {
        switch status {
        case 401, 403, 408, 429: return .unreachable
        case 400..<500: return .answered
        default: return .unreachable
        }
    }
}

/// Pause after revalidations that could not reach the server, so an
/// offline device does not send one doomed conditional request for every
/// stale cover it shows. Doubles from `base` up to `cap`; any success
/// (a 200 or 304 from any image request) lifts it.
public struct RevalidationBackoff: Sendable, Equatable {
    public let base: TimeInterval
    public let cap: TimeInterval
    public private(set) var failures = 0
    public private(set) var pausedUntil: Date?

    public init(base: TimeInterval = 30, cap: TimeInterval = 15 * 60) {
        self.base = base
        self.cap = cap
    }

    /// Whether a revalidation may start at `now`. A pause reaching
    /// further ahead than `cap` can only come from a clock that moved
    /// back, so it no longer holds.
    public func allows(at now: Date) -> Bool {
        guard let pausedUntil else { return true }
        let remaining = pausedUntil.timeIntervalSince(now)
        return remaining <= 0 || remaining > cap
    }

    public mutating func recordFailure(at now: Date) {
        failures += 1
        let exponent = Double(min(failures - 1, 30))
        let delay = min(base * pow(2, exponent), cap)
        pausedUntil = now.addingTimeInterval(delay)
    }

    public mutating func recordSuccess() {
        failures = 0
        pausedUntil = nil
    }
}
