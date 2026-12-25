import BookqCore
import Foundation
import os

/// One server, spoken to as one account.
final class Client: Sendable {
    enum Failure: Error {
        /// Not signed in, or no longer.
        case signedOut
        case status(Int)
        /// The server is still working on it.
        case later(TimeInterval)
        case garbled
    }

    let server: URL
    private let bearer: Bearer
    private let renew: @Sendable () async -> String?
    private let session: URLSession
    /// Page originals: many, large, and none of them kept in memory.
    private let files: URLSession

    init(server: URL, bearer: Bearer, renew: @escaping @Sendable () async -> String?) {
        self.server = server
        self.bearer = bearer
        self.renew = renew
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.timeoutIntervalForRequest = 40
        session = URLSession(configuration: c)
        c.httpMaximumConnectionsPerHost = 10
        c.timeoutIntervalForRequest = 60
        files = URLSession(configuration: c)
    }

    // An invalidated session answers the next request with an exception that
    // Swift cannot catch, and its async methods make their task where no lock
    // of ours reaches. So the sessions are only invalidated while no request
    // is inside one, if need be by the last one to leave.
    private struct Door {
        var isShut = false
        var inside = 0
        var tasks: [UUID: URLSessionTask] = [:]
    }
    private let door = OSAllocatedUnfairLock(initialState: Door())

    /// Ends every request; those made from now on fail at once.
    func cancelAll() {
        door.withLock {
            $0.isShut = true
            if $0.inside == 0 { return invalidate() }
            for t in $0.tasks.values { t.cancel() }
        }
    }

    private func invalidate() {
        session.invalidateAndCancel()
        files.invalidateAndCancel()
    }

    /// The only way to either session.
    private func enter<T>(_ started: (@Sendable (URLSessionTask) -> Void)? = nil,
                          _ work: (TaskHook) async throws -> T) async throws -> T {
        let id = UUID()
        try door.withLock {
            if $0.isShut { throw URLError(.cancelled) }
            $0.inside += 1
        }
        defer {
            door.withLock {
                $0.inside -= 1
                $0.tasks[id] = nil
                if $0.isShut, $0.inside == 0 { invalidate() }
            }
        }
        return try await work(TaskHook { [door] t in
            started?(t)
            door.withLock {
                $0.tasks[id] = t
                // Shut since this request came in.
                if $0.isShut { t.cancel() }
            }
        })
    }

    // MARK: Requests

    /// `path` is already percent-encoded. Values keep only unreserved
    /// characters: `URLQueryItem` leaves "+", which servers read as a space.
    func request(_ path: String, _ query: [(String, String)] = [], method: String = "GET",
                 body: Data? = nil, headers: [String: String] = [:]) -> URLRequest {
        var c = URLComponents(url: server, resolvingAgainstBaseURL: false)!
        let base = c.percentEncodedPath.hasSuffix("/") ? String(c.percentEncodedPath.dropLast()) : c.percentEncodedPath
        c.percentEncodedPath = base + path
        if !query.isEmpty {
            let free = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            c.percentEncodedQuery = query
                .map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: free) ?? "")" }
                .joined(separator: "&")
        }
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        r.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    private func signed(_ r: URLRequest, _ token: String?) -> URLRequest {
        var r = r
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return r
    }

    /// For someone else to send, while the current token is good.
    func signed(_ r: URLRequest) -> URLRequest { signed(r, bearer.token) }

    /// Run `once` with the current token, and once more with a new one if the
    /// server says that it has expired.
    private func authorized<T>(_ r: URLRequest,
                               _ once: (URLRequest) async throws -> (T, URLResponse)) async throws
        -> (T, HTTPURLResponse) {
        var asked = Date()
        var (body, resp) = try await once(signed(r, bearer.token))
        if (resp as? HTTPURLResponse)?.statusCode == 401 {
            guard let fresh = await renew() else { throw Failure.signedOut }
            asked = Date()
            (body, resp) = try await once(signed(r, fresh))
        }
        guard let http = resp as? HTTPURLResponse else { throw Failure.garbled }
        // The time in the header is that of the first byte, not of the last.
        if -asked.timeIntervalSinceNow < 10 { Clock.observe(http) }
        switch http.statusCode {
        case 200..<202, 203..<300, 304: return (body, http)
        case 202: throw Failure.later(Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 2)
        case 401: throw Failure.signedOut
        default: throw Failure.status(http.statusCode)
        }
    }

    func data(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await authorized(r) { r in try await enter { try await session.data(for: r, delegate: $0) } }
    }

    /// Download to a temporary file, reporting the task so that its priority
    /// can be changed while it runs.
    func download(_ r: URLRequest, started: @escaping @Sendable (URLSessionTask) -> Void) async throws -> URL {
        try await authorized(r) { r in try await enter(started) { try await files.download(for: r, delegate: $0) } }.0
    }

    private func decoded<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw Failure.garbled }
    }

    // MARK: Library

    enum Answer<T> {
        case same
        case new(T, etag: String?)
    }

    private func tagged<T: Decodable>(_ type: T.Type, _ r: URLRequest) async throws -> Answer<T> {
        let (d, h) = try await data(r)
        if h.statusCode == 304 { return .same }
        return .new(try decoded(type, d), etag: h.value(forHTTPHeaderField: "ETag"))
    }

    private struct Works: Decodable { var works: [Work] }

    func works(etag: String?) async throws -> Answer<[Work]> {
        let r = request("/api/v1/works", headers: etag.map { ["If-None-Match": $0] } ?? [:])
        switch try await tagged(Works.self, r) {
        case .same: return .same
        case .new(let w, let e): return .new(w.works, etag: e)
        }
    }

    /// The server goes through its folders. That is done when this returns, and
    /// takes a while where there are many books.
    func rescan() async throws {
        var r = request("/api/v1/index/refresh", method: "POST")
        r.timeoutInterval = 300
        _ = try await data(r)
    }

    /// Works that are not on the shelf, with only those of their volumes.
    func hiddenWorks() async throws -> [Work] {
        try decoded(Works.self, try await data(request("/api/v1/works", [("hidden", "only")])).0).works
    }

    /// `limit`: gives up after so many seconds without a word.
    func book(_ path: LibraryPath, etag: String?, wait: Int, limit: Double? = nil) async throws -> Answer<Book> {
        var r = request("/api/v1/book", [("path", path.raw), ("wait", "\(wait)")],
                        headers: etag.map { ["If-None-Match": $0] } ?? [:])
        if let limit { r.timeoutInterval = limit }
        return try await tagged(Book.self, r)
    }

    func previews(_ path: LibraryPath) async throws -> Data {
        try await data(request("/api/v1/book-previews", [("path", path.raw), ("wait", "25000")])).0
    }

    /// Some archives have to be unpacked from the start to reach a page. Who
    /// gives up on it early makes the server begin again.
    func original(_ file: LibraryPath, version: String) -> URLRequest {
        var r = request("/image/\(file.urlPath)", version.isEmpty ? [] : [("v", version)])
        r.timeoutInterval = 300
        return r
    }

    func thumb(_ file: LibraryPath, width: Int, version: String) async throws -> Data {
        try await data(request("/thumb/\(file.urlPath)", [("w", "\(width)"), ("v", version)])).0
    }

    // MARK: Reading

    private struct Position: Codable {
        var folder: String?
        var page: Int
        var total: Int
        var ts: Int
    }

    func readings() async throws -> [Reading] {
        struct All: Decodable { var positions: [Position] }
        let (d, _) = try await data(request("/api/v1/reading-positions"))
        return try decoded(All.self, d).positions.compactMap { p in
            p.folder.map { Reading(part: LibraryPath($0), page: p.page, total: p.total, ts: p.ts) }
        }
    }

    func put(_ r: Reading) async throws {
        let body = try JSONEncoder().encode(Position(folder: nil, page: r.page, total: max(r.total, 1), ts: r.ts))
        _ = try await data(request("/api/v1/reading-positions", [("folder", r.part.raw)], method: "PUT", body: body))
    }

    func notes(since rev: Int) async throws -> (rev: Int, notes: [Store.Note]) {
        try Self.notes(try await data(request("/api/v1/reader-state", [("since", "\(rev)")])).0)
    }

    /// Returns what the server had newer.
    func put(_ notes: [Store.Note]) async throws -> [Store.Note] {
        let items: [[String: Any]] = notes.map { n in
            let value = n.value.flatMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed)
            }
            return ["key": n.key, "value": value ?? NSNull(), "ts": n.ts]
        }
        let body = try JSONSerialization.data(withJSONObject: ["items": items])
        return try Self.notes(try await data(request("/api/v1/reader-state", method: "PUT", body: body)).0).notes
    }

    private static func notes(_ data: Data) throws -> (rev: Int, notes: [Store.Note]) {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rev = o["rev"] as? Int, let items = o["items"] as? [[String: Any]] else { throw Failure.garbled }
        return (rev, items.compactMap { i in
            guard let key = i["key"] as? String, let ts = i["ts"] as? Int else { return nil }
            let v = i["value"].flatMap { v in
                v is NSNull ? nil : try? JSONSerialization.data(withJSONObject: v, options: .fragmentsAllowed)
            }
            return Store.Note(key: key, value: v.map { String(decoding: $0, as: UTF8.self) }, ts: ts)
        })
    }

    // MARK: Hidden folders

    private struct Visibility: Decodable { var owner: String; var hiddenRoots: [LibraryPath] }

    private func visibility() async throws -> Visibility {
        try decoded(Visibility.self, try await data(request("/api/v1/folder-visibility")).0)
    }

    func hiddenRoots() async throws -> [LibraryPath] { try await visibility().hiddenRoots }

    func setHidden(_ roots: [LibraryPath], _ hidden: Bool) async throws {
        struct Change: Encodable { var root: String; var hidden: Bool }
        let owner = try await visibility().owner
        for root in roots {
            let body = try JSONEncoder().encode(Change(root: root.raw, hidden: hidden))
            _ = try await data(request("/api/v1/folder-visibility", method: "PUT", body: body,
                                       headers: ["x-bookq-visibility-owner": owner]))
        }
    }
}

private final class TaskHook: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let started: @Sendable (URLSessionTask) -> Void
    init(_ started: @escaping @Sendable (URLSessionTask) -> Void) { self.started = started }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { started(task) }
}
