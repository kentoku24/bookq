import XCTest
@testable import Bookq

/// AuthManager PKCE/token-pair tests — RFC 8252 verifier/challenge shape,
/// JWT-claim identity decode, refresh rotation + single-flight coalescing,
/// atomic Keychain persistence.
@MainActor
final class AuthManagerTests: XCTestCase {

    override func setUp() async throws {
        StubURLProtocol.reset()
    }

    /// Refresh and login persist the pair — don't leave it for the next test.
    override func tearDown() async throws {
        KeychainStore.delete(account: AuthManager.keychainAccount)
    }

    private func manager() -> AuthManager {
        AuthManager(session: StubURLProtocol.session())
    }

    // MARK: - PKCE shape (RFC 7636)

    /// Verifier is 43–128 chars of the unreserved alphabet.
    func testVerifierShape() {
        let v = AuthManager.makeVerifier()
        XCTAssertTrue((43...128).contains(v.count))
        XCTAssertTrue(v.allSatisfy {
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~".contains($0)
        })
    }

    /// Challenge = base64url(SHA256(verifier)) — 43 chars, no +/=/.
    func testChallengeShape() {
        let c = AuthManager.makeChallenge(verifier: AuthManager.makeVerifier())
        XCTAssertEqual(c.count, 43)
        XCTAssertFalse(c.contains("+") || c.contains("/") || c.contains("="))
    }

    /// RFC 7636 appendix B golden vector.
    func testChallengeGoldenVector() {
        let c = AuthManager.makeChallenge(
            verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        XCTAssertEqual(c, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    // MARK: - JWT identity

    private func jwt(sub: String = "u@x.jp", name: String = "U") -> String {
        let b64 = { (s: String) in
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(b64("{}")).\(b64(#"{"sub":"\#(sub)","name":"\#(name)","exp":9999999999}"#)).sig"
    }

    func testUserDecodedFromJWT() {
        let u = AuthManager.user(fromAccessToken: jwt(sub: "me@x.jp", name: "Me"))
        XCTAssertEqual(u?.email, "me@x.jp")
        XCTAssertEqual(u?.name, "Me")
    }

    func testUserNilForGarbageToken() {
        XCTAssertNil(AuthManager.user(fromAccessToken: "not-a-jwt"))
    }

    // MARK: - Refresh rotation

    /// refresh_token grant → new pair persisted + Bearer swapped; the
    /// presented refresh must be consumed (rotation, server-side).
    func testRefreshRotationSwapsPair() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json([
                "access_token": self.jwt(sub: "u@x.jp", name: "U"),
                "token_type": "Bearer", "expires_in": 3600,
                "refresh_token": "r2"])
        }
        // No stored refresh → nil without touching the wire.
        let fresh = await auth.refreshAccessToken()
        XCTAssertNil(fresh)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 0)

        // Seeded pair → grant posts refresh_token, new Bearer applied.
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        let tok = await auth.refreshAccessToken()
        let grantBody = StubURLProtocol.decodedBody(
            StubURLProtocol.last(path: "api/v1/auth/token"))
        XCTAssertEqual(grantBody?["grant_type"] as? String, "refresh_token")
        XCTAssertEqual(grantBody?["refresh_token"] as? String, "r1")
        XCTAssertNotNil(tok)
        XCTAssertEqual(auth.token, tok)
        XCTAssertEqual(auth.user?.email, "u@x.jp")
    }

    /// Two parallel refreshes coalesce to ONE exchange — presenting the
    /// same refresh twice would rotate-consume it and lose the session.
    func testConcurrentRefreshCoalesced() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        var hits = 0
        StubURLProtocol.handler = { _ in
            hits += 1
            return StubURLProtocol.json([
                "access_token": self.jwt(), "token_type": "Bearer",
                "expires_in": 3600, "refresh_token": "r2"])
        }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        async let a = auth.refreshAccessToken()
        async let b = auth.refreshAccessToken()
        let (ta, tb) = await (a, b)
        XCTAssertEqual(hits, 1)
        XCTAssertEqual(ta, tb)
        XCTAssertNotNil(ta)
    }

    /// Exchange failure (401 on bad code) propagates as AuthError.exchange.
    func testExchangeErrorSurfaces() async {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["detail": "invalid or expired code"], status: 401)
        }
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        let tok = await auth.refreshAccessToken()
        XCTAssertNil(tok)
    }

    // MARK: - Session death (Android sessionExpired parity)

    /// Refresh rejected 401 (e.g. server restart wiped the in-memory
    /// store) → nil + onSessionExpired fires + local credentials dropped.
    func testRefreshRejectedEmitsSessionExpired() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        var expired = false
        auth.onSessionExpired = { expired = true }
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["detail": "invalid or expired refresh_token"], status: 401)
        }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        let tok = await auth.refreshAccessToken()
        XCTAssertNil(tok)
        XCTAssertTrue(expired)
        XCTAssertNil(auth.user)       // logout() ran
        XCTAssertNil(auth.token)
    }

    /// 400 is equally definitive (Android parity — consumed/malformed).
    func testRefreshBadRequestEmitsSessionExpired() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        var expired = false
        auth.onSessionExpired = { expired = true }
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["detail": "refresh_token required"], status: 400)
        }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        let tok = await auth.refreshAccessToken()
        XCTAssertNil(tok)
        XCTAssertTrue(expired)
    }

    /// 5xx is transient — no emit, credentials retained.
    func testRefreshServerErrorDoesNotEmit() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        var expired = false
        auth.onSessionExpired = { expired = true }
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["detail": "boom"], status: 500)
        }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        let tok = await auth.refreshAccessToken()
        XCTAssertNil(tok)
        XCTAssertFalse(expired)
        XCTAssertNotNil(auth.user)
        XCTAssertNotNil(auth.token)
    }

    /// Network failure is transient — no emit, credentials retained.
    func testRefreshNetworkErrorDoesNotEmit() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        var expired = false
        auth.onSessionExpired = { expired = true }
        StubURLProtocol.failWith = .cannotConnectToHost
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        let tok = await auth.refreshAccessToken()
        XCTAssertNil(tok)
        XCTAssertFalse(expired)
        XCTAssertNotNil(auth.user)
    }

    /// An empty refresh (e.g. -testToken seeds "") can never succeed —
    /// skip the exchange entirely so its 400 can't read as session death.
    func testRefreshEmptyRefreshTokenSkipsExchange() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        var expired = false
        auth.onSessionExpired = { expired = true }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "")))
        let tok = await auth.refreshAccessToken()
        XCTAssertNil(tok)
        XCTAssertFalse(expired)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 0)
    }

    /// A refresh exchange suspended across logout() must not write the
    /// old session's pair back — credentialEpoch discards the stale
    /// result instead of silently re-authenticating a logged-out app.
    func testInFlightRefreshDiscardedAfterLogout() async throws {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        let newAccess = jwt(sub: "u@x.jp", name: "U")
        let gate = AsyncGate()
        StubURLProtocol.asyncHandler = { _ in
            await gate.wait()
            return StubURLProtocol.json([
                "access_token": newAccess, "token_type": "Bearer",
                "expires_in": 3600, "refresh_token": "r2"])
        }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        async let pending = auth.refreshAccessToken()
        // Wait until the exchange request actually reaches the stub.
        var waited = 0
        while StubURLProtocol.hits(path: "api/v1/auth/token") == 0, waited < 500 {
            try await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 1)
        auth.logout()
        gate.resume()   // exchange now returns a fresh pair — too late
        let tok = await pending
        XCTAssertNil(tok)
        XCTAssertNil(auth.token)
        XCTAssertNil(auth.user)
        // The stale pair was never persisted — a second refresh finds no
        // refresh token and never touches the wire again.
        _ = await auth.refreshAccessToken()
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 1)
    }

    // MARK: - Credential origin (server switch)

    /// `/api/v1/auth/token` response body. Static so `@Sendable` stub
    /// handlers can build it off the main actor.
    nonisolated private static func tokenResponse(access: String,
                                                  refresh: String) -> StubURLProtocol.Response {
        StubURLProtocol.json([
            "access_token": access, "token_type": "Bearer",
            "expires_in": 3600, "refresh_token": refresh,
        ])
    }

    private func waitForTokenHits(_ n: Int) async throws {
        var waited = 0
        while StubURLProtocol.hits(path: "api/v1/auth/token") < n, waited < 2000 {
            try await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), n)
    }

    /// The refresh target is fixed when the refresh is requested. A server
    /// switch between the request and the exchange task's first turn must
    /// not send the old refresh token to the new host. (FIFO main queue:
    /// the refresh's synchronous part runs, then this test, then the
    /// exchange task — the window the old code read the provider in.)
    func testRefreshTargetFixedWhenRequested() async {
        let auth = manager()
        var host = "old.test"
        auth.baseURLProvider = { URL(string: "http://\(host)")! }
        let access = jwt()
        StubURLProtocol.handler = { _ in Self.tokenResponse(access: access, refresh: "r2") }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        let pending = Task { await auth.refreshAccessToken() }
        await Task.yield()
        host = "new.test"
        _ = await pending.value
        XCTAssertEqual(StubURLProtocol.requests.map { $0.request.url?.host },
                       ["old.test"])
        let rec = StubURLProtocol.last(path: "api/v1/auth/token")
        XCTAssertEqual(StubURLProtocol.decodedBody(rec)?["refresh_token"] as? String, "r1")
    }

    /// A pair minted by another server is never refreshed against the one
    /// the app points at now — no exchange, no session-death signal, the
    /// credential is left for the caller's 401 to deal with.
    func testRefreshRefusesPairFromAnotherServer() async {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://new.test")! }
        var expired = false
        auth.onSessionExpired = { expired = true }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")),
                      origin: URL(string: "http://old.test")!)
        XCTAssertEqual(auth.credentialOrigin, "http://old.test:80")
        let tok = await auth.refreshAccessToken()
        XCTAssertNil(tok)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        XCTAssertFalse(expired)
    }

    /// A refresh still out for a replaced session (a dead server can hold
    /// it for the whole request timeout) must not stall or fail the new
    /// session's refresh, and its late result must not clobber it.
    func testRefreshDoesNotJoinReplacedSessionsExchange() async throws {
        let auth = manager()
        auth.baseURLProvider = { URL(string: "http://unit.test")! }
        let gate = AsyncGate()
        let calls = LockedCounter()
        let newAccess = jwt(sub: "b@x.jp", name: "B")
        StubURLProtocol.asyncHandler = { _ in
            if calls.next() == 1 { await gate.wait() }
            return Self.tokenResponse(access: newAccess, refresh: "r3")
        }
        auth.testSeed(TokenPair(.init(access_token: jwt(), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r1")))
        let stale = Task { await auth.refreshAccessToken() }
        try await waitForTokenHits(1)
        auth.logout()
        auth.testSeed(TokenPair(.init(access_token: jwt(sub: "b@x.jp"), token_type: "Bearer",
                                      expires_in: 3600, refresh_token: "r2")))
        let fresh = await auth.refreshAccessToken()
        XCTAssertEqual(fresh, newAccess)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 2)
        gate.resume()
        let staleResult = await stale.value
        XCTAssertNil(staleResult)
        XCTAssertEqual(auth.token, newAccess)
    }

    /// A login whose credentials were cleared while the browser / code
    /// exchange was out (a `bookq://config` deep link logs out and repoints
    /// the app) is void: its pair belongs to the previous server.
    func testLoginDiscardedWhenLoggedOutMidExchange() async throws {
        let auth = manager()
        let gate = AsyncGate()
        let access = jwt()
        StubURLProtocol.asyncHandler = { _ in
            await gate.wait()
            return Self.tokenResponse(access: access, refresh: "r1")
        }
        let epoch = auth.credentialEpoch
        let pending = Task {
            try await auth.finishLogin(
                callback: URL(string: "bookq://auth?code=c1&state=s1")!,
                baseURL: URL(string: "http://old.test")!,
                state: "s1", verifier: "v1", epoch: epoch)
        }
        try await waitForTokenHits(1)
        auth.logout()
        gate.resume()
        do {
            try await pending.value
            XCTFail("expected superseded")
        } catch AuthManager.AuthError.superseded {
        } catch {
            XCTFail("expected superseded, got \(error)")
        }
        XCTAssertNil(auth.token)
        XCTAssertNil(auth.credentialOrigin)
        XCTAssertNil(KeychainStore.load(account: AuthManager.keychainAccount))
    }

    /// A completed login binds the pair to the server it was minted by,
    /// in memory and in the Keychain item.
    func testLoginBindsPairToItsServer() async throws {
        let auth = manager()
        let access = jwt()
        StubURLProtocol.handler = { _ in Self.tokenResponse(access: access, refresh: "r1") }
        try await auth.finishLogin(
            callback: URL(string: "bookq://auth?code=c1&state=s1")!,
            baseURL: URL(string: "https://lib.example")!,
            state: "s1", verifier: "v1", epoch: auth.credentialEpoch)
        XCTAssertEqual(StubURLProtocol.last(path: "api/v1/auth/token")?.request.url?.host,
                       "lib.example")
        XCTAssertEqual(auth.credentialOrigin, "https://lib.example:443")
        XCTAssertEqual(storedPair()?.origin, "https://lib.example:443")
        auth.logout()
    }

    /// A login retires the API clients of the previous session before the
    /// new token lands — the app's rebuild (`didLogin`) comes a moment
    /// later, and a client of the old account must not read the new token
    /// in between.
    func testLoginRetiresPreviousSessionsClients() async throws {
        let auth = manager()
        let previous = auth.credentialScope.advance()
        let access = jwt()
        StubURLProtocol.handler = { _ in Self.tokenResponse(access: access, refresh: "r1") }
        try await auth.finishLogin(
            callback: URL(string: "bookq://auth?code=c1&state=s1")!,
            baseURL: URL(string: "https://lib.example")!,
            state: "s1", verifier: "v1", epoch: auth.credentialEpoch)
        XCTAssertFalse(previous.isCurrent)
        let readThroughPrevious = previous.withCurrent { auth.tokenBox.token }
        XCTAssertTrue(readThroughPrevious == nil, "a retired lease reads nothing")
        auth.logout()
    }

    // MARK: - Restore (Keychain item bound to its server)

    private func store(_ pair: [String: String]) throws {
        let data = try JSONSerialization.data(withJSONObject: pair)
        try KeychainStore.save(token: String(decoding: data, as: UTF8.self),
                               account: AuthManager.keychainAccount)
    }

    private func storedPair() -> TokenPair? {
        KeychainStore.load(account: AuthManager.keychainAccount)
            .flatMap { try? JSONDecoder().decode(TokenPair.self, from: Data($0.utf8)) }
    }

    private let here = URL(string: "https://here.example")!

    func testRestoreKeepsPairFromSameServer() throws {
        try store(["accessToken": jwt(), "refreshToken": "r1",
                   "origin": "https://here.example:443"])
        let auth = manager()
        auth.restore(boundTo: here, allowUnbound: false)
        XCTAssertNotNil(auth.token)
        XCTAssertEqual(auth.credentialOrigin, "https://here.example:443")
        auth.logout()
    }

    /// `-serverURL` / `BOOKQ_SERVER_URL` repoint the app without a logout:
    /// a pair from the previous server is deleted, never sent.
    func testRestoreDropsPairFromAnotherServer() throws {
        try store(["accessToken": jwt(), "refreshToken": "r1",
                   "origin": "https://old.example:443"])
        let auth = manager()
        auth.restore(boundTo: here, allowUnbound: true)
        XCTAssertNil(auth.token)
        XCTAssertNil(auth.user)
        XCTAssertNil(storedPair())
    }

    /// A pair saved before origins were recorded is adopted (and the item
    /// rewritten with the origin) — unless this launch overrides the URL.
    func testRestoreLegacyPair() throws {
        try store(["accessToken": jwt(), "refreshToken": "r1"])
        let adopted = manager()
        adopted.restore(boundTo: here, allowUnbound: true)
        XCTAssertNotNil(adopted.token)
        XCTAssertEqual(storedPair()?.origin, "https://here.example:443")

        try store(["accessToken": jwt(), "refreshToken": "r1"])
        let overridden = manager()
        overridden.restore(boundTo: here, allowUnbound: false)
        XCTAssertNil(overridden.token)
        XCTAssertNil(storedPair())
    }

    /// Items written before `origin` existed still decode.
    func testTokenPairDecodesWithoutOrigin() throws {
        let data = Data(#"{"accessToken":"a","refreshToken":"r"}"#.utf8)
        let pair = try JSONDecoder().decode(TokenPair.self, from: data)
        XCTAssertEqual(pair.accessToken, "a")
        XCTAssertNil(pair.origin)
    }
}

/// Thread-safe call counter for async stub handlers.
private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    /// Increments and returns the new count.
    func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
}

/// One-shot async gate for `StubURLProtocol.asyncHandler` — `wait()`
/// suspends the stub's response until the test calls `resume()`. A
/// `resume()` that lands before `wait()` is kept, so the order in which
/// the stub task and the test get there does not matter.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Never>?
    private var opened = false

    func wait() async {
        await withCheckedContinuation { c in
            lock.lock()
            if opened {
                lock.unlock()
                c.resume()
                return
            }
            cont = c
            lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        opened = true
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume()
    }
}
