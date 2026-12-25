import BookqCore
import Foundation

/// Authenticated user identity — decoded locally from the access-token
/// JWT claims (`sub`/`name`/`picture`); v1 has no /me endpoint.
struct AuthUser: Codable, Hashable {
    var email: String
    var name: String
    var picture: String?
}

/// `/api/v1/version` — {version, sha, build_date}.
struct VersionResponse: Codable, Hashable {
    var version: String
    var sha: String?
    var build_date: String?
}

/// `/api/v1/folder-visibility` response (one snapshot for the whole library).
/// Wire shape: {owner, revision, hiddenRoots} — verified against
/// `app/folder_visibility_routes.py` `_respond`.
struct VisibilitySnapshot: Codable, Hashable {
    var owner: String
    var revision: Int
    var hiddenRoots: [String]
}

/// `/api/v1/reading-positions` record — per-folder LWW, opaque folder
/// string. GET wraps in {positions:[…]} newest-first; PUT takes `folder`
/// on the query and {page,total,ts} in the body.
struct ReadingPosition: Codable, Hashable {
    var folder: String
    var page: Int
    var total: Int
    var ts: Int                    // client timestamp (ms)
}

struct PositionsResponse: Codable {
    var positions: [ReadingPosition]
}

/// PUT body — `folder` travels on the query, never in the body (v1).
struct PositionBody: Codable {
    var page: Int
    var total: Int
    var ts: Int
}

/// PUT/DELETE position response — {"status":"ok"|"stale"}.
struct PositionStatus: Codable {
    var status: String
}

/// One item of `/api/v1/reader-state`, compared by the bytes of its key.
struct ReaderStateItem: Codable, Sendable {
    var key: String
    /// nil: removed.
    var value: JSONValue?
    var ts: Int                    // client timestamp (ms)
}

extension ReaderStateItem {
    /// The server refuses an item without a `value`: null has to be there.
    func encode(to encoder: any Encoder) throws {
        var item = encoder.container(keyedBy: CodingKeys.self)
        try item.encode(key, forKey: .key)
        try item.encode(value, forKey: .value)
        try item.encode(ts, forKey: .ts)
    }
}

/// `/api/v1/reader-state` response. GET: what was written after `since`; PUT:
/// the items that lost to a newer one.
struct ReaderStateResponse: Codable, Sendable {
    var rev: Int
    var items: [ReaderStateItem]
}

/// PUT body.
struct ReaderStateBody: Codable {
    var items: [ReaderStateItem]
}

/// `/api/v1/search` response — {query, total, results:[ComicMetadata]}.
/// Results serialize `ComicMetadata.to_dict()` (snake_case keys).
struct SearchResponse: Codable {
    var query: String
    var total: Int
    var results: [ComicMetadata]
}

/// `/api/v1/facets` response — union of subtree_facets.
struct Facets: Codable {
    var artists: [String] = []
    var tags: [String] = []
}

/// `/api/v1/tree` response — every mode returns the same envelope:
/// `kind` "tree" (全木 / since-mismatch re-send) or "children" (depth
/// mode). `since` unchanged → bare 304 with no body.
struct TreeResponse: Codable {
    var kind: String
    var nodes: [TreeNode]
    var generation: Int
}

/// `/api/v1/images` response — direct children only, non-recursive.
/// `sizes` (optional) is aligned with `images`: each page's displayed pixel
/// size read from its header, `nil` where unknown. Absent for archives/PDF.
struct ImagesResponse: Codable {
    var folder: String
    var images: [String]
    var sizes: [PagePixelSize?]?
}

/// One page's displayed pixel size (EXIF orientation already applied).
struct PagePixelSize: Codable, Hashable {
    var w: Int
    var h: Int
}

/// `/api/v1/auth/token` response — short-lived access + rotating refresh.
struct TokenPairResponse: Codable {
    var access_token: String
    var token_type: String
    var expires_in: Int
    var refresh_token: String?
}
