import AuthenticationServices
import BookqCore
import Combine
import CryptoKit
import Foundation

/// Lock-protected token box — readable from any isolation domain so the
/// @Sendable request builder can attach Bearer headers off-actor.
final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    var token: String? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
}

/// Access + refresh pair — persisted as ONE Keychain item so the pair is
/// written atomically (a refresh response must never land half-saved).
/// `origin` (`CredentialOrigin.serialized`) is the server that minted the
/// pair; items saved before it existed decode it as nil.
struct TokenPair: Codable {
    var accessToken: String
    var refreshToken: String
    var origin: String?

    init(_ r: TokenPairResponse, origin: String? = nil) {
        accessToken = r.access_token
        refreshToken = r.refresh_token ?? ""
        self.origin = origin
    }
}

/// Holds the native bearer token pair and runs the RFC 8252 PKCE login:
/// `GET /auth/login?client=native&code_challenge=…` → `bookq://auth?code=…`
/// → `POST /api/v1/auth/token` (see `app/auth.py`, `app/auth_token.py`).
@MainActor
final class AuthManager: ObservableObject {
    static let callbackScheme = "bookq"
    /// Keychain account of the persisted pair.
    nonisolated static let keychainAccount = "native-token-pair"
    private let account = AuthManager.keychainAccount

    /// Nonisolated token storage for the API layer (see TokenBox).
    nonisolated let tokenBox = TokenBox()
    /// Generations of the API clients reading `tokenBox`. AppModel
    /// advances it on every client rebuild; a login advances it before
    /// installing the new pair, so a client of the previous session can
    /// never read the new token — not even in the moment between the login
    /// and the rebuild that follows it.
    nonisolated let credentialScope = CredentialScope()
    @Published private(set) var user: AuthUser?

    /// Injected for tests — defaults to a cookie-free ephemeral session
    /// (the token endpoint is Bearer bootstrap; no cookie auth mixing).
    private let session: URLSession
    init(session: URLSession? = nil) {
        if let session { self.session = session; return }
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        self.session = URLSession(configuration: c)
    }

    var token: String? { tokenBox.token }
    private var refreshToken: String?
    /// The server (`CredentialOrigin.serialized`) the current pair was
    /// minted by. A refresh goes only there; nil when signed out.
    private(set) var credentialOrigin: String?

    /// Restore the persisted pair at launch — only when it was minted by
    /// the server the app points at (`CredentialRestore`). A pair from
    /// another server is deleted, never sent: `-serverURL` /
    /// `BOOKQ_SERVER_URL` repoint the app without the logout every other
    /// server switch performs. `allowUnbound` = no such override this
    /// launch, so a pair saved before origins were recorded can be adopted.
    func restore(boundTo baseURL: URL?, allowUnbound: Bool) {
        guard let data = KeychainStore.load(account: account).flatMap({ Data($0.utf8) }),
              var pair = try? JSONDecoder().decode(TokenPair.self, from: data)
        else { return }
        let current = baseURL.flatMap(CredentialOrigin.init)
        switch CredentialRestore.decide(stored: pair.origin, current: current,
                                        allowUnbound: allowUnbound) {
        case .discard:
            logout()
            return
        case .bind:
            pair.origin = current?.serialized
            try? persist(pair)
        case .keep:
            break
        }
        tokenBox.token = pair.accessToken
        refreshToken = pair.refreshToken
        credentialOrigin = pair.origin
        apply(user: Self.user(fromAccessToken: pair.accessToken))
    }

    /// RFC 8252: PKCE login via system browser → `bookq://auth?code=&state=`
    /// → token exchange → Keychain.
    func login(baseURL: URL) async throws {
        // Captured before the browser opens: a logout or server switch
        // while it is up (a `bookq://config` deep link) voids this login.
        let epoch = credentialEpoch
        let verifier = Self.makeVerifier()
        let challenge = Self.makeChallenge(verifier: verifier)
        let state = Self.makeVerifier()

        var comps = URLComponents(url: baseURL.appendingPathComponent("auth/login"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "client", value: "native"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        let loginURL = comps.url!

        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(
                url: loginURL,
                callbackURLScheme: Self.callbackScheme
            ) { url, error in
                if let error {
                    let asErr = error as? ASWebAuthenticationSessionError
                    if asErr?.code == .canceledLogin {
                        cont.resume(throwing: AuthError.cancelled)
                    } else {
                        cont.resume(throwing: error)
                    }
                } else if let url {
                    cont.resume(returning: url)
                } else {
                    cont.resume(throwing: AuthError.noToken)
                }
            }
            session.presentationContextProvider = PresentationAnchor.shared
            session.prefersEphemeralWebBrowserSession = false
            session.start()
        }
        try await finishLogin(callback: callback, baseURL: baseURL,
                              state: state, verifier: verifier, epoch: epoch)
    }

    /// The part of `login` after the browser returns: validate the
    /// callback, exchange the code at `baseURL`, and install the pair —
    /// unless the credentials were replaced or cleared since `epoch`
    /// (logout, server switch, another login). The pair would then belong
    /// to a server the app no longer points at, and the next request would
    /// carry it to the new one.
    func finishLogin(callback: URL, baseURL: URL, state: String,
                     verifier: String, epoch: Int) async throws {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              let code = parts.queryItems?.first(where: { $0.name == "code" })?.value,
              !code.isEmpty
        else { throw AuthError.noToken }
        // CSRF guard: the echoed state must match the one we sent.
        guard parts.queryItems?.first(where: { $0.name == "state" })?.value == state
        else { throw AuthError.stateMismatch }

        let resp = try await exchange(baseURL: baseURL, body: [
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": verifier,
        ])
        guard credentialEpoch == epoch else { throw AuthError.superseded }
        let pair = TokenPair(resp, origin: CredentialOrigin(baseURL)?.serialized)
        try persist(pair)
        // A refresh exchange from the previous session may still be in
        // flight — bump the epoch so its result is discarded on resume.
        credentialEpoch += 1
        // Retire the previous session's clients before the token lands.
        credentialScope.advance()
        self.tokenBox.token = pair.accessToken
        self.refreshToken = pair.refreshToken
        self.credentialOrigin = pair.origin
        apply(user: Self.user(fromAccessToken: pair.accessToken))
    }

    /// Rotation contract: the presented refresh token is consumed whether
    /// or not it was still valid — a replayed old token dies. Concurrent
    /// 401s coalesce on one in-flight exchange — of the same credential
    /// epoch only: an exchange still out for a replaced session (a dead
    /// server can hold it for the full request timeout) must not stall or
    /// fail the new session's refresh.
    private var refreshTask: (epoch: Int, task: Task<String?, Never>)?
    /// An exchange is out. Its answer holds the only refresh token there is:
    /// the server forgot the old one when it was asked.
    var isRefreshing: Bool { refreshTask != nil }

    /// Bumped on every credential replace/clear (logout, login, testSeed).
    /// An exchange suspended across one of those must not write the old
    /// session's pair back — nor clobber a newer login — when it resumes.
    private(set) var credentialEpoch = 0

    /// Return a fresh access token, or nil when refresh is impossible /
    /// failed (caller then drops to the login screen).
    func refreshAccessToken() async -> String? {
        if let inFlight = refreshTask, inFlight.epoch == credentialEpoch {
            return await inFlight.task.value
        }
        // An empty refresh can never succeed — exchanging it would earn a
        // 400 that reads as session death (e.g. -testToken seeds "").
        guard let refreshToken, !refreshToken.isEmpty else { return nil }
        // The target is fixed now, when the refresh is requested, and only
        // if it is the server that minted this refresh token. Reading it
        // later (when the task first runs) could pick up a server switch
        // that happened in between and send this token to the new host.
        guard let base = baseURLProvider?(), let origin = credentialOrigin,
              CredentialOrigin(base)?.serialized == origin
        else { return nil }
        let epoch = credentialEpoch
        let t = Task { [weak self] () -> String? in
            guard let self else { return nil }
            do {
                let resp = try await self.exchange(baseURL: base, body: [
                    "grant_type": "refresh_token",
                    "refresh_token": refreshToken,
                ])
                let pair = TokenPair(resp, origin: origin)
                guard self.credentialEpoch == epoch else { return nil }
                try self.persist(pair)
                self.tokenBox.token = pair.accessToken
                self.refreshToken = pair.refreshToken
                self.apply(user: Self.user(fromAccessToken: pair.accessToken))
                return pair.accessToken
            } catch AuthError.exchange(let status) where status == 400 || status == 401 {
                // Refresh rejected server-side — the presented token was
                // consumed or is unknown (e.g. a restart wiped the
                // in-memory store). Android sessionExpired parity: drop
                // local credentials and notify; the app routes to Login.
                // Network failures and 5xx fall through as transient nil.
                // A stale exchange (credentials replaced mid-flight) must
                // not re-logout the newer session or re-emit the signal.
                guard self.credentialEpoch == epoch else { return nil }
                self.logout()
                self.onSessionExpired?()
                return nil
            } catch {
                return nil
            }
        }
        refreshTask = (epoch, t)
        let value = await t.value
        if refreshTask?.task == t { refreshTask = nil }
        return value
    }

    /// The server the app points at — set by AppModel. A refresh reads it
    /// once, when requested, and goes ahead only if it is the server that
    /// minted the pair.
    var baseURLProvider: (() -> URL?)?

    /// Definitive session-death signal — fired once when the refresh
    /// exchange is rejected (400/401). AppModel routes a live session to
    /// `.login`; transient failures (network, 5xx) never fire it.
    var onSessionExpired: (@MainActor () -> Void)?

    #if DEBUG
    /// Test hook — inject a pair as if login/refresh had returned it,
    /// minted by `origin` (default: the server `baseURLProvider` names).
    /// Debug-only: a release build has no way to install a credential
    /// that did not come from the server's token endpoint.
    func testSeed(_ pair: TokenPair, origin: URL? = nil) {
        credentialEpoch += 1
        credentialScope.advance()
        tokenBox.token = pair.accessToken
        refreshToken = pair.refreshToken
        credentialOrigin = (origin ?? baseURLProvider?())
            .flatMap(CredentialOrigin.init)?.serialized
        apply(user: Self.user(fromAccessToken: pair.accessToken))
    }
    #endif

    private func persist(_ pair: TokenPair) throws {
        let data = try JSONEncoder().encode(pair)
        try KeychainStore.save(token: String(decoding: data, as: UTF8.self),
                               account: account)
    }

    /// POST /api/v1/auth/token — unauthenticated bootstrap endpoint.
    private func exchange(baseURL: URL, body: [String: String]) async throws -> TokenPairResponse {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/v1/auth/token"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw AuthError.noToken }
        guard (200..<300).contains(http.statusCode) else {
            throw AuthError.exchange(http.statusCode)
        }
        return try JSONDecoder().decode(TokenPairResponse.self, from: data)
    }

    func apply(user: AuthUser?) {
        self.user = user
    }

    func logout() {
        credentialEpoch += 1
        KeychainStore.delete(account: account)
        tokenBox.token = nil
        refreshToken = nil
        credentialOrigin = nil
        user = nil
    }

    // MARK: - PKCE / JWT helpers

    /// RFC 7636 §4.1 — 43–128 chars of unreserved alphabet.
    static func makeVerifier() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return String((0..<64).map { _ in alphabet.randomElement()! })
    }

    /// `BASE64URL-ENCODE(SHA256(verifier))`.
    static func makeChallenge(verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decode the JWT payload's `sub`/`name`/`picture` — the token was
    /// minted for this client, so claim trust is inherent (no signature
    /// check needed client-side).
    static func user(fromAccessToken token: String) -> AuthUser? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = obj["sub"] as? String, !email.isEmpty
        else { return nil }
        return AuthUser(email: email,
                          name: (obj["name"] as? String) ?? email,
                          picture: obj["picture"] as? String)
    }

    enum AuthError: LocalizedError {
        case cancelled, noToken, stateMismatch, exchange(Int)
        /// Logged out or repointed while the login was in progress.
        case superseded
        var errorDescription: String? {
            switch self {
            case .cancelled: return "ログインがキャンセルされました"
            case .noToken: return "認証トークンを取得できませんでした"
            case .stateMismatch: return "認証状態が一致しません (state)"
            case .exchange(let s): return "トークン交換に失敗しました (HTTP \(s))"
            case .superseded:
                return "ログイン中に接続先が変わったため中断しました。もう一度ログインしてください"
            }
        }
    }
}
