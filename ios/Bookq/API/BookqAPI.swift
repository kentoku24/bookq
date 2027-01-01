import BookqCore
import Foundation
import os

/// HTTP client for the bookq API. Attaches `Authorization: Bearer` when a
/// token is present and handles the `/api/v1/tree` 202 rebuild handshake.
/// Connectivity verdict hook (docs/offline-spec.md §5 iOS): `send`
/// classifies every request outcome and reports it here. 2xx → success;
/// unreachable URLErrors and 502/503/504 → fail; anything else (4xx,
/// 500, decode errors, cancellations) is neutral — the server answered.
struct ConnectivityReporter: Sendable {
    var success: @Sendable () -> Void
    var unreachable: @Sendable () -> Void
}

final class BookqAPI: Sendable {
    let baseURL: URL
    private let session: URLSession
    private let tokenProvider: @Sendable () -> String?
    /// 401 recovery: refresh the access token and return the new Bearer.
    /// Nil return = refresh failed → the 401 propagates (→ re-login).
    private let tokenRefresher: (@Sendable () async -> String?)?
    /// Verdict sink — nil in tests/harnesses that don't own a state machine.
    private let reporter: ConnectivityReporter?
    /// The credential scope this client was built in (`AppModel.configureAPI`
    /// advances it on every rebuild). Once stale, the client attaches no
    /// Bearer and starts no refresh: it would read the shared token box,
    /// which by then holds the replacement server's or account's token.
    /// nil = unscoped (unit tests, the onboarding health probe).
    private let lease: CredentialScope.Lease?
    /// nil: nothing holds the requests back.
    private let gate: ScreenGate?
    /// The only origin this client sends a Bearer to.
    private let origin: CredentialOrigin?
    /// The last `/api/v1/works` answers, by `hiddenOnly` — what a 304
    /// stands for. They live as long as the client: a server or account
    /// switch builds a new one.
    private let worksAnswers = OSAllocatedUnfairLock<[Bool: WorksAnswer]>(initialState: [:])

    private struct WorksAnswer: Sendable {
        var etag: String
        var listing: WorksListing
    }

    init(baseURL: URL, session: URLSession = .shared,
         tokenProvider: @escaping @Sendable () -> String?,
         tokenRefresher: (@Sendable () async -> String?)? = nil,
         reporter: ConnectivityReporter? = nil,
         lease: CredentialScope.Lease? = nil,
         gate: ScreenGate? = nil) {
        self.baseURL = baseURL
        self.session = session
        self.tokenProvider = tokenProvider
        self.tokenRefresher = tokenRefresher
        self.reporter = reporter
        self.lease = lease
        self.gate = gate
        self.origin = CredentialOrigin(baseURL)
    }

    /// False once the app rebuilt its client — every call then throws
    /// `APIError.staleCredentialScope` without touching the network.
    var isCurrent: Bool { lease?.isCurrent ?? true }

    /// Whether there is a Bearer to send. Still so after a 401, the renewal
    /// got no answer: refused, it would have ended the sign-in.
    var isSignedIn: Bool {
        guard let lease else { return tokenProvider() != nil }
        return lease.withCurrent(tokenProvider).flatMap { $0 } != nil
    }

    /// Returns once requests go out at all (`ScreenGate`). For a caller whose
    /// time limit must not run out before that.
    func mayAsk() async throws { try await gate?.pass() }

    /// `ws(s)://<host>/ws/reader-sync` — the dual-reader sync endpoint.
    /// Bearer auth rides the upgrade request (server accepts it on the WS
    /// handshake exactly like HTTP routes).
    var readerSyncURL: URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else { return nil }
        switch comps.scheme {
        case "https": comps.scheme = "wss"
        case "http": comps.scheme = "ws"
        default: return nil
        }
        comps.path = "/ws/reader-sync"
        comps.query = nil
        return comps.url
    }

    // MARK: - Requests

    /// Query-value charset: RFC 3986 unreserved only. `URLQueryItem` leaves
    /// "+" literal and form-decoders (Starlette parse_qsl) read it as a
    /// space — folder paths containing "+" must arrive as %2B (web parity:
    /// encodeURIComponent). `percentEncodedQuery` takes the string
    /// verbatim, so encode once here; assigning `query` would re-encode %.
    private static let queryValueAllowed: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-._~")
        return s
    }()

    /// Serialize query items with strict percent-encoding.
    private func applyQuery(_ comps: inout URLComponents, _ items: [URLQueryItem]) {
        guard !items.isEmpty else { return }
        comps.percentEncodedQuery = items.map { item in
            let name = item.name.addingPercentEncoding(
                withAllowedCharacters: Self.queryValueAllowed) ?? item.name
            guard let value = item.value else { return name }
            let v = value.addingPercentEncoding(
                withAllowedCharacters: Self.queryValueAllowed) ?? value
            return "\(name)=\(v)"
        }.joined(separator: "&")
    }

    private func makeRequest(path: String,
                             query: [URLQueryItem] = [],
                             method: String = "GET",
                             headers: [String: String] = [:]) -> URLRequest {
        var comps = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false)!
        applyQuery(&comps, query)
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        // Bearer-authed JSON must never replay from URLCache — RFC 7231
        // heuristically caches error responses, and a stale 404 caught
        // during a server restart poisons later boots until it expires.
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    /// Every request goes out through here; the Bearer is attached at send
    /// time (`authorize`), never when the request is built, so a request
    /// built before a rebuild can't leave with a token read afterwards.
    ///
    /// `unavailableIsAnswer`: a 503 is this endpoint's own word about one
    /// book or list, not a sign that the server is gone — it must not turn
    /// the whole app offline.
    ///
    /// `hidesFailure`: that it failed is not reported, or the shelf would go
    /// offline and come back for it. For what the user did not ask for and
    /// sees nothing of, and for what may take the server longer than we wait.
    private func send(_ req: URLRequest, unavailableIsAnswer: Bool = false,
                      hidesFailure: Bool = false) async throws -> (Data, HTTPURLResponse) {
        try await mayAsk()
        var first = req
        try authorize(&first)
        var (data, resp) = try await sendOnce(first, unavailableIsAnswer: unavailableIsAnswer,
                                              hidesFailure: hidesFailure)
        guard var http = resp as? HTTPURLResponse else {
            throw APIError.protocolError
        }
        // RFC 6750: an expired access token answers 401 — refresh once and
        // replay the request with the rotated Bearer (refresh rotation is
        // serialized inside AuthManager, so parallel 401s coalesce).
        if http.statusCode == 401, let tokenRefresher {
            // The app can have left since the request went out.
            try await mayAsk()
            // The first leg can come back after the app rebuilt its client
            // (server switch, re-login). Don't start a refresh for a scope
            // that is gone — it would rotate the replacement session's
            // token — and check again after the exchange, which is another
            // point where the scope can move on underneath us.
            try ensureCurrent()
            let fresh = await tokenRefresher()
            try ensureCurrent()
            if let fresh {
                var retry = req
                try authorize(&retry, token: fresh)
                (data, resp) = try await sendOnce(retry, unavailableIsAnswer: unavailableIsAnswer,
                                                  hidesFailure: hidesFailure)
                guard let h2 = resp as? HTTPURLResponse else {
                    throw APIError.protocolError
                }
                http = h2
            }
        }
        return (data, http)
    }

    private func ensureCurrent() throws {
        if let lease, !lease.isCurrent { throw APIError.staleCredentialScope }
    }

    /// Attach the Bearer for this client's scope: `token` (what the
    /// refresher just returned) or the provider's current one. Throws —
    /// and nothing is sent — when the URL is outside `baseURL`'s origin or
    /// the scope moved on. The scope check and the token read are one
    /// atomic step (`Lease.withCurrent`), so a token installed after the
    /// rebuild can never be read here.
    private func authorize(_ req: inout URLRequest, token: String? = nil) throws {
        guard let url = req.url, let origin, CredentialOrigin(url) == origin else {
            throw APIError.foreignOrigin
        }
        let read = { token ?? self.tokenProvider() }
        let bearer: String?
        if let lease {
            guard let current = lease.withCurrent(read) else {
                throw APIError.staleCredentialScope
            }
            bearer = current
        } else {
            bearer = read()
        }
        req.setValue(bearer.map { "Bearer \($0)" }, forHTTPHeaderField: "Authorization")
    }

    /// One network leg + spec §5 verdict reporting. The classification is
    /// per *outcome*: an unreachable URLError or a proxy-band 5xx means
    /// the server did not answer; any other status is a real response
    /// (neutral), and 2xx proves reachability.
    private func sendOnce(_ req: URLRequest, unavailableIsAnswer: Bool,
                          hidesFailure: Bool) async throws -> (Data, URLResponse) {
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) {
                    reporter?.success()
                } else if !hidesFailure, Self.unansweredStatuses.contains(http.statusCode),
                          !(unavailableIsAnswer && http.statusCode == 503) {
                    reporter?.unreachable()
                }
            }
            return (data, resp)
        } catch let e as URLError {
            if !hidesFailure, Self.isUnreachable(e) { reporter?.unreachable() }
            throw e
        }
    }

    /// spec §5 iOS: the no-response error set (parity with web TypeError /
    /// SW `Response.error()`). `.cancelled` is intentionally absent —
    /// aborts are caller-driven, never connectivity evidence.
    static func isUnreachable(_ e: URLError) -> Bool {
        switch e.code {
        case .notConnectedToInternet, .timedOut, .cannotConnectToHost,
             .networkConnectionLost, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private static let unansweredStatuses = [502, 503, 504]

    /// The same of what a request threw: the server did not answer it. Nor
    /// did it with 401, as long as there is a sign-in: then the renewal got no
    /// answer. Refused, it would have ended the sign-in.
    static func saysUnreachable(_ error: any Error) -> Bool {
        if let error = error as? URLError { return isUnreachable(error) }
        switch error {
        case APIError.status(let status): return unansweredStatuses.contains(status)
        case APIError.unauthorized(let status): return status == 401
        default: return false
        }
    }

    /// Decode JSON or map a non-2xx status to APIError.
    private func decode<T: Decodable>(_ type: T.Type,
                                      _ data: Data,
                                      _ resp: HTTPURLResponse) throws -> T {
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw APIError.unauthorized(status: resp.statusCode)
        }
        guard (200..<300).contains(resp.statusCode) else {
            throw APIError.status(resp.statusCode)
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw APIError.decode(error)
        }
    }

    // MARK: - Endpoints

    /// GET /api/v1/health — unauthenticated liveness.
    /// `onlineCheck` adds web parity markers (`?online_check=1` +
    /// `X-Online-Check: 1`): the web Service Worker (sw.js) detects
    /// them and bypasses its NetworkFirst cache so the probe really
    /// hits the network — native has no SW but keeps the wire shape.
    func health(onlineCheck: Bool = false) async throws {
        var query: [URLQueryItem] = []
        var headers: [String: String] = [:]
        if onlineCheck {
            query.append(URLQueryItem(name: "online_check", value: "1"))
            headers["X-Online-Check"] = "1"
        }
        let (_, resp) = try await send(makeRequest(
            path: "api/v1/health", query: query, headers: headers))
        // web parity: fetch `r.ok` is the whole 2xx band.
        guard (200..<300).contains(resp.statusCode) else {
            throw APIError.status(resp.statusCode)
        }
    }

    /// GET /api/v1/version — also the boot auth probe: 401 = login needed.
    func version() async throws -> VersionResponse {
        let (data, resp) = try await send(makeRequest(path: "api/v1/version"))
        return try decode(VersionResponse.self, data, resp)
    }

    /// GET /api/v1/tree. Retries through 202 rebuild responses using
    /// `Retry-After`. All 200 bodies are the {kind,nodes,generation}
    /// envelope — a `since` mismatch re-sends kind="tree" with the new
    /// generation, so callers always get a generation without parsing ETag.
    func tree(since generation: Int? = nil,
              etag: String? = nil) async throws -> TreeResult {
        var attempt = 0
        while true {
            var query: [URLQueryItem] = []
            if let generation {
                query.append(URLQueryItem(name: "since", value: String(generation)))
            }
            var headers: [String: String] = [:]
            if let etag { headers["If-None-Match"] = etag }
            let (data, resp) = try await send(makeRequest(
                path: "api/v1/tree", query: query, headers: headers))
            switch resp.statusCode {
            case 202:
                attempt += 1
                guard attempt < 20 else { throw APIError.status(202) }
                let wait = Double(resp.value(forHTTPHeaderField: "Retry-After") ?? "2") ?? 2
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            case 304:
                return .notModified
            case 401, 403:
                throw APIError.unauthorized(status: resp.statusCode)
            case 200..<300:
                do {
                    let env = try JSONDecoder().decode(TreeResponse.self, from: data)
                    let newETag = resp.value(forHTTPHeaderField: "ETag")
                    return .nodes(kind: env.kind, nodes: env.nodes,
                                  generation: env.generation, etag: newETag)
                } catch {
                    throw APIError.decode(error)
                }
            default:
                throw APIError.status(resp.statusCode)
            }
        }
    }

    /// GET /api/v1/images?folder= — direct image entries of a leaf (files,
    /// archive entries or PDF pages). `folder` is a composed path.
    func images(folder: String) async throws -> [String] {
        try await imageListing(folder: folder).images
    }

    /// The full `/api/v1/images` envelope, including the optional per-page
    /// `sizes` the reader lays spreads out with before any image arrives.
    func imageListing(folder: String) async throws -> ImagesResponse {
        let q = [URLQueryItem(name: "folder", value: folder)]
        let (data, resp) = try await send(makeRequest(path: "api/v1/images", query: q))
        return try decode(ImagesResponse.self, data, resp)
    }

    // MARK: - Works / book

    /// GET /api/v1/works — works and their volumes, without the hidden
    /// ones; `hiddenOnly` asks for exactly those instead. Conditional: an
    /// unchanged list answers 304 and the previous one is returned.
    func works(hiddenOnly: Bool = false) async throws -> WorksListing {
        let kept = worksAnswers.withLock { $0[hiddenOnly] }
        var headers: [String: String] = [:]
        if let kept { headers["If-None-Match"] = kept.etag }
        let (data, resp) = try await send(makeRequest(
            path: "api/v1/works",
            query: hiddenOnly ? [URLQueryItem(name: "hidden", value: "only")] : [],
            headers: headers), unavailableIsAnswer: true)
        if let kept, resp.statusCode == 304 { return kept.listing }
        let listing = try decode(WorksListing.self, data, resp)
        let etag = resp.value(forHTTPHeaderField: "ETag")
        worksAnswers.withLock {
            $0[hiddenOnly] = etag.map { WorksAnswer(etag: $0, listing: listing) }
        }
        return listing
    }

    /// The ETag of the last `works` answer; tells whether it changed.
    func worksETag(hiddenOnly: Bool = false) -> String? {
        worksAnswers.withLock { $0[hiddenOnly]?.etag }
    }

    /// GET /api/v1/book — one volume with the server's facts about its
    /// pages. `path` is the volume's own (`WorksListing.place(ofLeaf:)`); a
    /// chapter's answers 404. `wait` lets the server hold the answer, up to
    /// that many milliseconds, until every page is measured.
    func bookFacts(path: String, etag: String? = nil,
                   wait: Int? = nil) async throws -> BookFactsResult {
        var query = [URLQueryItem(name: "path", value: path)]
        if let wait { query.append(URLQueryItem(name: "wait", value: String(wait))) }
        var headers: [String: String] = [:]
        if let etag { headers["If-None-Match"] = etag }
        let (data, resp) = try await send(makeRequest(
            path: "api/v1/book", query: query, headers: headers), unavailableIsAnswer: true)
        if etag != nil, resp.statusCode == 304 { return .notModified }
        return .facts(try decode(BookFacts.self, data, resp),
                      etag: resp.value(forHTTPHeaderField: "ETag"))
    }

    /// How long the server may hold a `book-previews` answer while it makes
    /// the pictures, in milliseconds.
    static let previewsWait = 25_000

    private func bookPreviewsRequest(path: String, headers: [String: String] = [:]) -> URLRequest {
        makeRequest(path: "api/v1/book-previews",
                    query: [URLQueryItem(name: "path", value: path),
                            URLQueryItem(name: "wait", value: String(Self.previewsWait))],
                    headers: headers)
    }

    /// What `bookPreviews(path:)` asks for — also the name the device keeps
    /// the answer under (`PreviewStore`).
    func bookPreviewsURL(path: String) -> URL { bookPreviewsRequest(path: path).url! }

    /// GET /api/v1/book-previews — a small picture of every page of a volume
    /// (`PreviewPack`). `path` is the volume's own, as for `bookFacts`.
    func bookPreviews(path: String, etag: String? = nil) async throws -> BookPreviewsResult {
        let (data, resp) = try await send(
            bookPreviewsRequest(path: path, headers: etag.map { ["If-None-Match": $0] } ?? [:]),
            unavailableIsAnswer: true)
        switch resp.statusCode {
        case 202:
            let wait = resp.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2
            return .making(retryAfter: wait.isFinite && wait > 0 ? wait : 2)
        case 304 where etag != nil:
            return .notModified
        case 200..<300:
            return .pack(data, etag: resp.value(forHTTPHeaderField: "ETag"))
        case 401, 403:
            throw APIError.unauthorized(status: resp.statusCode)
        default:
            throw APIError.status(resp.statusCode)
        }
    }

    /// GET /api/v1/book for its status alone: 404 for a volume that cannot
    /// be opened, 503 for one that cannot be read just now.
    func bookStatus(path: String) async throws -> Int {
        let (_, resp) = try await send(makeRequest(
            path: "api/v1/book", query: [URLQueryItem(name: "path", value: path)]),
            unavailableIsAnswer: true)
        return resp.statusCode
    }

    // MARK: - Image URLs

    /// Build a URL from an *already-encoded* path (via ImageURL.encodePath).
    /// `appendingPathComponent` would re-encode "%" → "%25", so use
    /// percentEncodedPath directly.
    private func encodedURL(_ encodedPath: String, query: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        var base = comps.percentEncodedPath
        if base == "/" { base = "" }
        comps.percentEncodedPath = base + "/" + encodedPath
        applyQuery(&comps, query)
        return comps.url!
    }

    func thumbURL(folder: String, name: String, w: Int = 400) -> URL {
        let rel = folder.isEmpty ? name : folder + "/" + name
        return encodedURL("thumb/" + ImageURL.encodePath(rel),
                          query: [URLQueryItem(name: "w", value: String(w))])
    }

    /// Multi-thumb composite sprite — one request for the whole tile grid.
    /// `names` are `thumbs[]` entries (each may contain "/"), `rows` comes
    /// from `BrowseModel.multiThumbSpec`.
    func thumbSpriteURL(folder: String, names: [String], rows: [Int], w: Int = 400) -> URL {
        var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/v1/thumb-sprite"),
            resolvingAgainstBaseURL: false)!
        let encodedNames = names.map(ImageURL.encodeSegment).joined(separator: ",")
        applyQuery(&comps, [
            URLQueryItem(name: "folder", value: folder),
            URLQueryItem(name: "w", value: String(w)),
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "rows", value: rows.map(String.init).joined(separator: ",")),
        ])
        // names must be percent-encoded *inside* the query manually because
        // URLQueryItem would encode "," too.
        var s = comps.url!.absoluteString
        s += "&names=\(encodedNames)"
        return URL(string: s)!
    }

    /// Reader page URL — `/view/` (normalized) or `/image/` (original).
    /// `width` requests the `/view/?w=` fast-tier rendition (ignored for
    /// `original`, which has no server-side resize).
    func pageURL(folder: String, name: String, original: Bool,
                 width: Int? = nil) -> URL {
        let rel = folder.isEmpty ? name : folder + "/" + name
        var query: [URLQueryItem] = []
        if !original, let width {
            query = [URLQueryItem(name: "w", value: String(width))]
        }
        return encodedURL("\(original ? "image" : "view")/" + ImageURL.encodePath(rel),
                          query: query)
    }

    /// Absolute URL for an already-encoded API path + optional query.
    func absolute(_ encodedPath: String, query: [URLQueryItem] = []) -> URL {
        encodedURL(encodedPath, query: query)
    }

    /// Authenticated image GET — the image pipeline's fetch. Passing
    /// `ifNoneMatch` (the ETag the disk cache holds) makes it conditional:
    /// an unchanged image answers 304 → `.notModified`, without a body.
    /// viewer-rs sends an ETag with every `/image`, `/view` and `/thumb`
    /// 200 and answers a matching If-None-Match with 304 (after the auth
    /// check, so the Bearer rides along — and a 401 is refreshed once like
    /// any request). Reader pages and archive entries can be tens of MB,
    /// and solid-RAR page extraction decompresses every preceding entry
    /// server-side — far beyond the 60s default request timeout.
    ///
    /// The pipeline always fetches through the *current* client, so a URL
    /// built by the previous server's client can reach a newer one here;
    /// `send` refuses any URL outside this client's origin
    /// (`APIError.foreignOrigin`) instead of handing it this server's token,
    /// and attaches the Bearer itself right before sending.
    func imageFetch(url: URL, ifNoneMatch: String? = nil,
                    isUnasked: Bool = false) async throws -> ImageFetchResult {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 300
        if let ifNoneMatch {
            req.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }
        let (data, resp) = try await send(req, hidesFailure: isUnasked)
        if ifNoneMatch != nil, resp.statusCode == 304 { return .notModified }
        guard resp.statusCode == 200 else {
            throw APIError.status(resp.statusCode)
        }
        return .data(data, etag: resp.value(forHTTPHeaderField: "ETag"))
    }

    /// Unconditional image bytes — the offline downloader.
    func imageData(url: URL, isUnasked: Bool = false) async throws -> Data {
        switch try await imageFetch(url: url, isUnasked: isUnasked) {
        case .data(let data, _): return data
        // Not sent without If-None-Match; kept a failure all the same.
        case .notModified: throw APIError.status(304)
        }
    }

    /// The request for a page, signed in as of now, for the system to send
    /// when it sees fit (`Courier`). Throws where `send` would.
    func pageRequest(folder: String, name: String, original: Bool) throws -> URLRequest {
        var req = URLRequest(url: pageURL(folder: folder, name: name, original: original))
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 300
        try authorize(&req)
        return req
    }

    // MARK: - Reading position / visibility

    /// GET /api/v1/reading-positions — `{positions[]}` newest-first;
    /// `folder` scopes to one work.
    func readingPositions(folder: String? = nil) async throws -> [ReadingPosition] {
        var q: [URLQueryItem] = []
        if let folder { q.append(URLQueryItem(name: "folder", value: folder)) }
        let (data, resp) = try await send(
            makeRequest(path: "api/v1/reading-positions", query: q))
        return try decode(PositionsResponse.self, data, resp).positions
    }

    /// PUT /api/v1/reading-positions?folder=… — `folder` rides the query,
    /// body is exactly {page,total,ts}. 2xx = accepted ("ok"/"stale" is
    /// informational — web treats any 2xx as sent); decode best-effort.
    func putReadingPosition(_ pos: ReadingPosition) async throws -> PositionStatus? {
        var req = makeRequest(path: "api/v1/reading-positions",
                              query: [URLQueryItem(name: "folder", value: pos.folder)],
                              method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(
            PositionBody(page: pos.page, total: pos.total, ts: pos.ts))
        let (data, resp) = try await send(req)
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw APIError.unauthorized(status: resp.statusCode)
        }
        guard (200..<300).contains(resp.statusCode) else {
            throw APIError.status(resp.statusCode)
        }
        return try? JSONDecoder().decode(PositionStatus.self, from: data)
    }

    /// DELETE /api/v1/reading-positions — `folder` nil wipes all records.
    func deleteReadingPosition(folder: String? = nil) async throws {
        var q: [URLQueryItem] = []
        if let folder { q.append(URLQueryItem(name: "folder", value: folder)) }
        let (_, resp) = try await send(
            makeRequest(path: "api/v1/reading-positions", query: q, method: "DELETE"))
        guard (200..<300).contains(resp.statusCode) else {
            throw APIError.status(resp.statusCode)
        }
    }

    /// GET /api/v1/reader-state — the notes written after `rev`, a number
    /// from an earlier answer (0: all of them).
    func readerState(since rev: Int) async throws -> ReaderStateResponse {
        let (data, resp) = try await send(makeRequest(
            path: "api/v1/reader-state",
            query: [URLQueryItem(name: "since", value: String(rev))]), unavailableIsAnswer: true)
        return try decode(ReaderStateResponse.self, data, resp)
    }

    /// PUT /api/v1/reader-state — all of them or none: one item the server
    /// does not accept answers 400 for the whole request.
    func putReaderState(_ items: [ReaderStateItem]) async throws -> ReaderStateResponse {
        var req = makeRequest(path: "api/v1/reader-state", method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(ReaderStateBody(items: items))
        let (data, resp) = try await send(req, unavailableIsAnswer: true)
        return try decode(ReaderStateResponse.self, data, resp)
    }

    func folderVisibility() async throws -> VisibilitySnapshot {
        let (data, resp) = try await send(makeRequest(path: "api/v1/folder-visibility"))
        return try decode(VisibilitySnapshot.self, data, resp)
    }

    /// PUT /api/v1/folder-visibility — body exactly {root,hidden}, owner proof
    /// via `X-Bookq-Visibility-Owner`. 409 = owner mismatch (stale account),
    /// 404 = root not a current top-level folder (hide only). The response
    /// is the authoritative post-write snapshot.
    func setFolderVisibility(root: String, hidden: Bool, owner: String) async throws -> VisibilitySnapshot {
        var req = makeRequest(path: "api/v1/folder-visibility", method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(owner, forHTTPHeaderField: "X-Bookq-Visibility-Owner")
        struct Body: Encodable { var root: String; var hidden: Bool }
        req.httpBody = try JSONEncoder().encode(Body(root: root, hidden: hidden))
        let (data, resp) = try await send(req)
        return try decode(VisibilitySnapshot.self, data, resp)
    }

    // MARK: - Search / facets

    /// `_fetchBuilding` equivalent (search/facets.js): 202 index-building
    /// responses retry on `min(1500*(n+1),5000)` backoff, max 10 attempts.
    /// Staleness is the caller's generation guard — Task cancellation also
    /// aborts a retry loop mid-flight.
    private func fetchBuilding(path: String, query: [URLQueryItem])
        async throws -> (Data, HTTPURLResponse)? {
        for attempt in 0..<10 {
            try Task.checkCancellation()
            let (data, resp) = try await send(makeRequest(path: path, query: query))
            try Task.checkCancellation()
            if resp.statusCode != 202 { return (data, resp) }
            let wait = min(1.5 * Double(attempt + 1), 5.0)
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        return nil
    }

    /// GET /api/v1/search — `doSearch` equivalent. Filters: artist/tag comma-
    /// joined (server ANDs keys, ORs within a key), sort fixed relevance.
    /// `includeHidden` opts out of the caller's hidden-root exclusion
    /// (owner-scoped server-side — never another user's set). nil = still
    /// building after 10 attempts or cancelled.
    func search(q: String, artist: [String], tag: [String],
                includeHidden: Bool) async throws -> SearchResponse? {
        var query = [URLQueryItem(name: "q", value: q)]
        if !artist.isEmpty { query.append(URLQueryItem(name: "artist", value: artist.joined(separator: ","))) }
        if !tag.isEmpty { query.append(URLQueryItem(name: "tag", value: tag.joined(separator: ","))) }
        query.append(URLQueryItem(name: "sort", value: "relevance"))
        if includeHidden { query.append(URLQueryItem(name: "include_hidden", value: "1")) }
        guard let (data, resp) = try await fetchBuilding(
            path: "api/v1/search", query: query) else { return nil }
        return try decode(SearchResponse.self, data, resp)
    }

    /// GET /api/v1/facets — `loadFacets` equivalent. `path` scopes to
    /// a subtree ("" = whole library).
    func facets(path: String = "", includeHidden: Bool) async throws -> Facets? {
        var query: [URLQueryItem] = []
        if !path.isEmpty { query.append(URLQueryItem(name: "path", value: path)) }
        if includeHidden { query.append(URLQueryItem(name: "include_hidden", value: "1")) }
        guard let (data, resp) = try await fetchBuilding(
            path: "api/v1/facets", query: query) else { return nil }
        return try decode(Facets.self, data, resp)
    }

    /// POST /api/v1/index/refresh — synchronous metadata rebuild. The whole
    /// library is read again, which may take longer than the 60 s we wait;
    /// the server finishes it all the same.
    func refresh() async throws {
        let (_, resp) = try await send(makeRequest(path: "api/v1/index/refresh", method: "POST"),
                                       hidesFailure: true)
        guard (200..<300).contains(resp.statusCode) else {
            throw APIError.status(resp.statusCode)
        }
    }
}

enum TreeResult {
    /// `kind` is "tree" (full) or "children" (shallow); generation always
    /// present in v1 envelopes.
    case nodes(kind: String, nodes: [TreeNode], generation: Int, etag: String?)
    case notModified
}

/// One `BookqAPI.bookFacts` answer.
enum BookFactsResult: Sendable {
    case facts(BookFacts, etag: String?)
    /// 304 to a conditional request: the kept facts are still current.
    case notModified
}

/// One `BookqAPI.bookPreviews` answer.
enum BookPreviewsResult: Sendable {
    /// 200: the body as sent (`PreviewPack`) and its ETag.
    case pack(Data, etag: String?)
    /// 202: the server is still making them; ask again in so many seconds.
    case making(retryAfter: TimeInterval)
    /// 304 to a conditional request: the kept pack is still current.
    case notModified
}

/// One image GET (`BookqAPI.imageFetch`).
enum ImageFetchResult: Sendable, Equatable {
    /// 200: the bytes and the ETag the server sent with them.
    case data(Data, etag: String?)
    /// 304 to a conditional request: the cached bytes are still current.
    case notModified
}

enum APIError: LocalizedError {
    case unauthorized(status: Int)
    case status(Int)
    case decode(Error)
    case protocolError
    /// The app rebuilt its API client (server switch, re-login) while this
    /// call was pending; nothing was sent with the replacement's token.
    case staleCredentialScope
    /// The URL is not on this client's server; no request was sent.
    case foreignOrigin

    var errorDescription: String? {
        switch self {
        case .unauthorized(let s): return "認証が必要です (HTTP \(s))"
        case .status(let s): return "サーバーエラー (HTTP \(s))"
        case .decode(let e): return "レスポンス解析エラー: \(e.localizedDescription)"
        case .protocolError: return "不正なレスポンス"
        case .staleCredentialScope: return "接続先かアカウントが切り替わったため中断しました"
        case .foreignOrigin: return "接続先のサーバー以外には送信できません"
        }
    }
}
