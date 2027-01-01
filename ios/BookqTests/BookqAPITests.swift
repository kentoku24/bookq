import BookqCore
import XCTest
@testable import Bookq

/// BookqAPI wire-level tests against the v1 contract — 202 index-building
/// retry, 304 generation match, 401 → refresh → retry Bearer swap.
final class BookqAPITests: XCTestCase {

    override func setUp() async throws { StubURLProtocol.reset() }

    private let treeEnv: [String: Any] = [
        "kind": "tree", "generation": 7,
        "nodes": [["name": "a", "type": "folder"]],
    ]

    /// 202 (index building) retries on Retry-After then unwraps the
    /// {kind,nodes,generation} envelope (test_index_building_202 parity).
    func testTree202Then200() async throws {
        var hits = 0
        StubURLProtocol.handler = { _ in
            hits += 1
            return hits == 1
                ? StubURLProtocol.json([:], status: 202, headers: ["Retry-After": "0"])
                : StubURLProtocol.json(self.treeEnv)
        }
        let r = try await StubURLProtocol.api().tree()
        guard case .nodes(let kind, let nodes, let gen, _) = r else {
            return XCTFail("expected .nodes")
        }
        XCTAssertEqual(hits, 2)
        XCTAssertEqual(kind, "tree")
        XCTAssertEqual(gen, 7)
        XCTAssertEqual(nodes.count, 1)
    }

    /// 304 (since generation matches) → .notModified — no body decode.
    func testTree304NotModified() async throws {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json([:], status: 304)
        }
        let r = try await StubURLProtocol.api().tree(since: 7)
        guard case .notModified = r else { return XCTFail("expected .notModified") }
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/tree"), 1)
    }

    /// `since` rides the query; ETag rides If-None-Match.
    func testTreeSinceAndEtagOnWire() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 304) }
        _ = try await StubURLProtocol.api().tree(since: 3, etag: "\"d-g3\"")
        let rec = StubURLProtocol.last(path: "api/v1/tree")
        let comps = URLComponents(url: rec!.request.url!, resolvingAgainstBaseURL: false)
        XCTAssertEqual(comps?.queryItems?.first { $0.name == "since" }?.value, "3")
        XCTAssertEqual(rec?.request.value(forHTTPHeaderField: "If-None-Match"), "\"d-g3\"")
    }

    /// 401 → tokenRefresher → retry with the rotated Bearer; parallel 401s
    /// coalesce on one refresh (RFC 6750 / rotation contract).
    func test401RefreshThenRetry() async throws {
        var auths: [String?] = []
        StubURLProtocol.handler = { req in
            auths.append(req.value(forHTTPHeaderField: "Authorization"))
            return auths.count == 1
                ? StubURLProtocol.json([:], status: 401)
                : StubURLProtocol.json(self.treeEnv)
        }
        final class Counter: @unchecked Sendable { var n = 0 }
        let refreshCalls = Counter()
        let api = BookqAPI(baseURL: URL(string: "http://unit.test")!,
                           session: StubURLProtocol.session(),
                           tokenProvider: { "t1" },
                           tokenRefresher: { refreshCalls.n += 1; return "t2" })
        let r = try await api.tree()
        guard case .nodes = r else { return XCTFail("expected .nodes") }
        XCTAssertEqual(auths, ["Bearer t1", "Bearer t2"])
        XCTAssertEqual(refreshCalls.n, 1)
    }

    /// Refresh failure → the 401 propagates as unauthorized (→ re-login).
    func test401RefreshFailsPropagates() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 401) }
        let api = BookqAPI(baseURL: URL(string: "http://unit.test")!,
                           session: StubURLProtocol.session(),
                           tokenProvider: { "t1" },
                           tokenRefresher: { nil })
        do {
            _ = try await api.tree()
            XCTFail("expected unauthorized")
        } catch APIError.unauthorized { }
    }

    // MARK: - Credential scope (server switch / re-login)

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        func inc() { lock.lock(); n += 1; lock.unlock() }
    }

    private func scopedAPI(_ lease: CredentialScope.Lease,
                           token: @escaping @Sendable () -> String? = { "old" },
                           refresher: (@Sendable () async -> String?)? = nil) -> BookqAPI {
        BookqAPI(baseURL: URL(string: "http://unit.test")!,
                 session: StubURLProtocol.session(),
                 tokenProvider: token, tokenRefresher: refresher, lease: lease)
    }

    private func expectStale(_ api: BookqAPI,
                             file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await api.tree()
            XCTFail("expected staleCredentialScope", file: file, line: line)
        } catch APIError.staleCredentialScope {
        } catch {
            XCTFail("expected staleCredentialScope, got \(error)", file: file, line: line)
        }
    }

    /// A current client attaches the box's token at send time.
    func testCurrentScopeAttachesToken() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.json(self.treeEnv) }
        let api = scopedAPI(CredentialScope().advance())
        XCTAssertTrue(api.isCurrent)
        _ = try await api.tree()
        XCTAssertEqual(StubURLProtocol.last(path: "api/v1/tree")?.request
            .value(forHTTPHeaderField: "Authorization"), "Bearer old")
    }

    /// Retired before the call went out (server switch / re-login): the
    /// shared box already holds the replacement's token, so nothing may be
    /// sent at all.
    func testStaleScopeSendsNothing() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json(self.treeEnv) }
        let scope = CredentialScope()
        let api = scopedAPI(scope.advance(), token: { "replacement" })
        scope.advance()
        XCTAssertFalse(api.isCurrent)
        await expectStale(api)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    /// Retired while the first leg was out and it came back 401: no
    /// refresh (it would rotate the replacement session's token) and no
    /// retry.
    func testScopeRetiredDuringRequestSkipsRefresh() async {
        let scope = CredentialScope()
        StubURLProtocol.asyncHandler = { _ in
            scope.advance()
            return StubURLProtocol.json([:], status: 401)
        }
        let refreshCalls = Counter()
        let api = scopedAPI(scope.advance(), refresher: {
            refreshCalls.inc()
            return "replacement"
        })
        await expectStale(api)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/tree"), 1)
        XCTAssertEqual(refreshCalls.value, 0)
    }

    /// Retired while the refresh exchange was out: the token it returns is
    /// the replacement session's and must not reach this server. A nil
    /// refresh in that state reads as stale too, not as this session's
    /// 401 (which would send the new session to the login screen).
    func testScopeRetiredDuringRefreshSkipsRetry() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 401) }
        for fresh in ["replacement", nil] as [String?] {
            StubURLProtocol.requests = []
            let scope = CredentialScope()
            let api = scopedAPI(scope.advance(), refresher: {
                scope.advance()
                return fresh
            })
            await expectStale(api)
            XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/tree"), 1)
            XCTAssertFalse(StubURLProtocol.requests.contains {
                $0.request.value(forHTTPHeaderField: "Authorization") == "Bearer replacement"
            })
        }
    }

    /// The scope stays current through the refresh → normal 401 recovery.
    func testCurrentScopeRefreshesAndRetries() async throws {
        var auths: [String?] = []
        StubURLProtocol.handler = { req in
            auths.append(req.value(forHTTPHeaderField: "Authorization"))
            return auths.count == 1
                ? StubURLProtocol.json([:], status: 401)
                : StubURLProtocol.json(self.treeEnv)
        }
        let api = scopedAPI(CredentialScope().advance(), refresher: { "rotated" })
        _ = try await api.tree()
        XCTAssertEqual(auths, ["Bearer old", "Bearer rotated"])
    }

    /// The image pipeline fetches through the newest client, so a URL built
    /// for the previous server can reach it: refused without a request,
    /// never sent with this server's token. Scheme and port count.
    func testImageDataRefusesForeignOrigin() async {
        let api = scopedAPI(CredentialScope().advance())
        for raw in ["http://old.test/view/a.jpg", "https://unit.test/view/a.jpg",
                    "http://unit.test:8080/view/a.jpg"] {
            do {
                _ = try await api.imageData(url: URL(string: raw)!)
                XCTFail("expected foreignOrigin for \(raw)")
            } catch APIError.foreignOrigin {
            } catch {
                XCTFail("expected foreignOrigin for \(raw), got \(error)")
            }
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    /// Same-origin image URLs keep working and carry the Bearer.
    func testImageDataSameOriginCarriesToken() async throws {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Response(status: 200, body: Data([1, 2, 3]))
        }
        let api = scopedAPI(CredentialScope().advance())
        let data = try await api.imageData(
            url: api.pageURL(folder: "作品", name: "p 1.jpg", original: false))
        XCTAssertEqual(data, Data([1, 2, 3]))
        XCTAssertEqual(StubURLProtocol.requests.first?.request
            .value(forHTTPHeaderField: "Authorization"), "Bearer old")
    }

    /// `+` and other reserved chars in folder paths must be percent-encoded
    /// on the wire — URLQueryItem leaves "+" literal and the server reads
    /// it as a space, which broke downloads for "+" folders (#414).
    func testImagesFolderQueryEncoding() async throws {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["folder": "a+b", "images": ["p1.jpg"]])
        }
        _ = try await StubURLProtocol.api().images(folder: "a+b/第1話 x")
        let rec = StubURLProtocol.last(path: "api/v1/images")
        XCTAssertEqual(
            rec?.request.url?.absoluteString,
            "http://unit.test/api/v1/images?folder=a%2Bb%2F%E7%AC%AC1%E8%A9%B1%20x")
    }

    /// search() unwraps the 202 → 200 {query,total,results} envelope.
    func testSearch202Then200() async throws {
        var hits = 0
        StubURLProtocol.handler = { _ in
            hits += 1
            return hits == 1
                ? StubURLProtocol.json([:], status: 202)
                : StubURLProtocol.json([
                    "query": "x", "total": 0, "results": []])
        }
        let r = try await StubURLProtocol.api().search(
            q: "x", artist: [], tag: [], includeHidden: false)
        XCTAssertEqual(hits, 2)
        XCTAssertEqual(r?.total, 0)
    }

    // MARK: - Connectivity reporter (docs/offline-spec.md §5)

    private final class Verdicts: @unchecked Sendable {
        var ok = 0, fail = 0
    }

    private func apiWithReporter(_ v: Verdicts) -> BookqAPI {
        BookqAPI(baseURL: URL(string: "http://unit.test")!,
                 session: StubURLProtocol.session(),
                 tokenProvider: { nil },
                 reporter: ConnectivityReporter(
                    success: { v.ok += 1 },
                    unreachable: { v.fail += 1 }))
    }

    /// A 2xx body is the only "online" proof — the server answered.
    func testReporter2xxIsSuccess() async throws {
        let v = Verdicts()
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        try await apiWithReporter(v).health()
        XCTAssertEqual(v.ok, 1); XCTAssertEqual(v.fail, 0)
    }

    /// No response at all (unreachable URLError) → fail verdict.
    func testReporterUnreachableErrorIsFail() async {
        let v = Verdicts()
        StubURLProtocol.failWith = .notConnectedToInternet
        try? await apiWithReporter(v).health()
        XCTAssertEqual(v.ok, 0); XCTAssertEqual(v.fail, 1)
    }

    /// Proxy-band 5xx means the server did not answer → fail verdict.
    func testReporter503IsFail() async {
        let v = Verdicts()
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 503) }
        try? await apiWithReporter(v).health()
        XCTAssertEqual(v.ok, 0); XCTAssertEqual(v.fail, 1)
    }

    /// A real 4xx/5xx response is neutral — the server answered, the
    /// machine must not demote over an application-level error.
    func testReporter404IsNeutral() async {
        let v = Verdicts()
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 404) }
        try? await apiWithReporter(v).health()
        XCTAssertEqual(v.ok, 0); XCTAssertEqual(v.fail, 0)
    }

    /// A rescan the server does not finish in time says nothing about the
    /// connection: the shelf would go offline while the server works.
    func testARescanWithoutAnAnswerIsNeutral() async {
        let v = Verdicts()
        StubURLProtocol.failWith = .timedOut
        try? await apiWithReporter(v).refresh()
        StubURLProtocol.failWith = nil
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 504) }
        try? await apiWithReporter(v).refresh()
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        XCTAssertEqual(v.ok, 0); XCTAssertEqual(v.fail, 0)
    }

    /// Cancellations are caller-driven (intentional aborts) — never
    /// connectivity evidence (spec §5 note).
    func testReporterCancelledIsNeutral() async {
        let v = Verdicts()
        StubURLProtocol.failWith = .cancelled
        try? await apiWithReporter(v).health()
        XCTAssertEqual(v.ok, 0); XCTAssertEqual(v.fail, 0)
    }

    /// Image GET: a 200 hands back the ETag; with `ifNoneMatch` the ETag
    /// rides If-None-Match (next to the Bearer) and a 304 maps to
    /// `.notModified`. The offline downloader's `imageData` stays
    /// unconditional.
    func testImageFetchIsConditionalWithIfNoneMatch() async throws {
        StubURLProtocol.handler = { req in
            if req.value(forHTTPHeaderField: "If-None-Match") == "\"e1\"" {
                return StubURLProtocol.Response(status: 304, body: Data())
            }
            return StubURLProtocol.Response(status: 200, body: Data([1, 2, 3]),
                                            headers: ["ETag": "\"e1\""])
        }
        let api = BookqAPI(baseURL: URL(string: "http://unit.test")!,
                           session: StubURLProtocol.session(),
                           tokenProvider: { "t1" })
        let url = api.pageURL(folder: "a", name: "1.png", original: false)

        let fresh = try await api.imageFetch(url: url)
        XCTAssertEqual(fresh, .data(Data([1, 2, 3]), etag: "\"e1\""))
        XCTAssertNil(StubURLProtocol.requests.last?.request
            .value(forHTTPHeaderField: "If-None-Match"))

        let again = try await api.imageFetch(url: url, ifNoneMatch: "\"e1\"")
        XCTAssertEqual(again, .notModified)
        let sent = try XCTUnwrap(StubURLProtocol.requests.last?.request)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "If-None-Match"), "\"e1\"")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer t1")

        let bytes = try await api.imageData(url: url)
        XCTAssertEqual(bytes, Data([1, 2, 3]))
        XCTAssertNil(StubURLProtocol.requests.last?.request
            .value(forHTTPHeaderField: "If-None-Match"))
    }

    /// Any other status is an error carrying the status, conditional or not.
    func testImageFetchMapsOtherStatuses() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.Response(status: 404, body: Data()) }
        let url = StubURLProtocol.api().pageURL(folder: "a", name: "gone.png", original: true)
        do {
            _ = try await StubURLProtocol.api().imageFetch(url: url, ifNoneMatch: "\"e1\"")
            XCTFail("expected a status error")
        } catch APIError.status(let status) {
            XCTAssertEqual(status, 404)
        }
    }
}
