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

/// Which page an image URL shows, whatever the rendition: `/view/<p>`,
/// `/image/<p>` and `/thumb/<p>?w=…` of the same `<p>` on the same server
/// are one page — so a page-list or scrubber thumbnail already in memory
/// can stand in for the reader page it shows.
///
/// The page path is compared as bytes: percent escapes are decoded (hex
/// case and needless escapes do not matter), nothing is normalised, so an
/// NFC and an NFD spelling of a name stay two pages. The route is the
/// first image segment, as in `ImageCacheClass`, so a server mounted under
/// a path prefix works and a folder called `thumb` inside a page path is
/// just part of the path. The query (`w=`) is not part of the page.
public struct ImagePageKey: Hashable, Sendable {
    /// scheme://host:port and the path before the route segment.
    let origin: String
    /// The page path after the route segment, escapes decoded.
    let path: [UInt8]

    /// nil when `url` does not show one page: `/api/v1/thumb-sprite` (a
    /// sheet of several), a path without an image route, an empty page
    /// path.
    public init?(url: URL) {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = comps.scheme?.lowercased() else { return nil }
        let segments = Array(comps.percentEncodedPath.utf8)
            .split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard let route = segments.firstIndex(where: { Self.routes.contains(Array($0)) }),
              !segments[route].elementsEqual("thumb-sprite".utf8) else { return nil }
        let page = Array(segments[(route + 1)...].map(Self.decodingEscapes)
            .joined(separator: [UInt8(ascii: "/")]))
        guard !page.isEmpty else { return nil }
        let prefix = segments[..<route]
            .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/")
        let host = comps.host?.lowercased() ?? ""
        let port = comps.port.map { ":\($0)" } ?? ""
        origin = "\(scheme)://\(host)\(port)\(prefix)"
        path = page
    }

    private static let routes: [[UInt8]] = ["thumb", "thumb-sprite", "view", "image"]
        .map { Array($0.utf8) }

    /// `%XX` (either hex case) → the byte; every other byte as is.
    private static func decodingEscapes(_ segment: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(segment.count)
        var i = segment.startIndex
        while i < segment.endIndex {
            if segment[i] == UInt8(ascii: "%"), i + 2 < segment.endIndex,
               let hi = hexValue(segment[i + 1]), let lo = hexValue(segment[i + 2]) {
                out.append(hi << 4 | lo)
                i += 3
            } else {
                out.append(segment[i])
                i += 1
            }
        }
        return out
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        default: return nil
        }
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
    /// stamp means "never validated" and is due at once. `askedAt`: the user
    /// asked then what is new, so what was validated before that is due.
    public func needsRevalidation(etag: String?, validatedAt: Date?, now: Date,
                                  askedAt: Date? = nil) -> Bool {
        guard let etag, !etag.isEmpty else { return false }
        guard let validatedAt else { return true }
        if let askedAt, validatedAt < askedAt { return true }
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
    /// The server answered about this image (404, 410, … and 501: it has
    /// no picture by this name, as after a volume was replaced by one whose
    /// files have other names). The cached bytes stay, and this image is not
    /// asked about again until the next interval — retrying sooner would get
    /// the same answer.
    case answered

    /// Classifies an HTTP status other than 200/304.
    public static func classify(status: Int) -> RevalidationFailure {
        switch status {
        case 401, 403, 408, 429: return .unreachable
        case 400..<500, 501: return .answered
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
