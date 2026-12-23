import AuthenticationServices
import CryptoKit
import Foundation

/// The tokens of one server, readable from any thread.
private struct TokenPair: Codable {
    /// They were issued by this server and are never sent to another.
    var server: String
    var access: String
    var refresh: String
}

private struct TokenResponse: Decodable {
    var access_token: String
    var refresh_token: String?
}

/// Signing in to one server and staying signed in.
///
/// RFC 8252 with PKCE: `/auth/login?client=native` in the system browser,
/// back through `bookq://auth?code=…`, then `/api/v1/auth/token`.
@MainActor
final class Credentials {
    static let scheme = "bookq"

    enum Failure: LocalizedError {
        case cancelled, noToken, badState, refused(Int)
        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .noToken, .badState: "サインインを完了できませんでした。もう一度お試しください。"
            case .refused(let s): "サーバーがサインインを受け付けませんでした (\(s))。"
            }
        }
    }

    let server: URL
    nonisolated let bearer = Bearer()
    /// The server refused to renew the sign-in.
    var onExpired: (() -> Void)?

    private var refresh = ""
    private var renewal: Task<String?, Never>?
    /// Changes whenever the tokens do, so that a renewal that was under way
    /// cannot bring back what was replaced or removed.
    private var epoch = 0
    private let session: URLSession
    private var keychainAccount: String { "tokens" }

    init(server: URL) {
        self.server = server
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        session = URLSession(configuration: c)
        guard let text = KeychainStore.load(account: keychainAccount),
              let pair = try? JSONDecoder().decode(TokenPair.self, from: Data(text.utf8)),
              pair.server == server.absoluteString else { return }
        bearer.token = pair.access
        refresh = pair.refresh
    }

    var isSignedIn: Bool { bearer.token != nil }

    /// Who is signed in, as far as the token says.
    var email: String? { bearer.token.flatMap(Self.claims(in:))?.sub?.lowercased() }

    /// Have a token that lasts for a while without this app, if possible.
    /// False when there is none that the server would accept.
    func prolong() async -> Bool {
        func left() -> Double {
            guard let token = bearer.token, let end = Self.claims(in: token)?.exp else { return .infinity }
            return end - Date().timeIntervalSince1970
        }
        if left() < 2400, !refresh.isEmpty { _ = await renew() }
        return left() > 60
    }

    func signIn() async throws {
        let verifier = Self.random(), state = Self.random()
        var link = URLComponents(url: server.appending(path: "auth/login"), resolvingAgainstBaseURL: false)!
        link.queryItems = [
            URLQueryItem(name: "client", value: "native"),
            URLQueryItem(name: "code_challenge", value: Self.challenge(verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        let back: URL = try await withCheckedThrowingContinuation { done in
            let web = ASWebAuthenticationSession(url: link.url!, callbackURLScheme: Self.scheme) { url, error in
                if let url {
                    done.resume(returning: url)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    done.resume(throwing: Failure.cancelled)
                } else {
                    done.resume(throwing: error ?? Failure.noToken)
                }
            }
            web.presentationContextProvider = PresentationAnchor.shared
            web.start()
        }
        let answer = URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { answer.first { $0.name == name }?.value }
        guard value("state") == state else { throw Failure.badState }
        guard let code = value("code"), !code.isEmpty else { throw Failure.noToken }
        let r = try await exchange(["grant_type": "authorization_code", "code": code,
                                    "code_verifier": verifier])
        keep(r)
    }

    func signOut() {
        epoch += 1
        bearer.token = nil
        refresh = ""
        KeychainStore.delete(account: keychainAccount)
    }

    /// A fresh access token, or nil when there is none to be had right now.
    /// Several callers share one exchange: a refresh token works only once.
    func renew() async -> String? {
        if let renewal { return await renewal.value }
        guard !refresh.isEmpty else {
            onExpired?()
            return nil
        }
        let started = epoch, token = refresh
        let task = Task { () -> String? in
            do {
                let r = try await exchange(["grant_type": "refresh_token", "refresh_token": token])
                guard started == epoch else { return nil }
                keep(r)
                return r.access_token
            } catch Failure.refused(let status) where status == 400 || status == 401 {
                guard started == epoch else { return nil }
                // Whose books these are is still known: the old access token
                // says so, and that is all it is good for now.
                epoch += 1
                refresh = ""
                save()
                onExpired?()
                return nil
            } catch {
                return nil
            }
        }
        renewal = task
        defer { renewal = nil }
        return await task.value
    }

    #if DEBUG
    /// Tests bring a token of their own; it is not written to the keychain.
    func use(testToken: String) { bearer.token = testToken }
    #endif

    private func keep(_ r: TokenResponse) {
        epoch += 1
        bearer.token = r.access_token
        refresh = r.refresh_token ?? ""
        save()
    }

    private func save() {
        guard let access = bearer.token else { return }
        let pair = TokenPair(server: server.absoluteString, access: access, refresh: refresh)
        if let data = try? JSONEncoder().encode(pair) {
            try? KeychainStore.save(token: String(decoding: data, as: UTF8.self), account: keychainAccount)
        }
    }

    private func exchange(_ body: [String: String]) async throws -> TokenResponse {
        var req = URLRequest(url: server.appending(path: "api/v1/auth/token"))
        req.httpMethod = "POST"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure.refused(status) }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private static func random() -> String {
        let letters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return String((0..<64).map { _ in letters.randomElement()! })
    }

    private static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private static func challenge(_ verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private struct Claims: Decodable {
        var sub: String?
        var exp: Double?
    }

    private static func claims(in token: String) -> Claims? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b = parts[1].replacing("-", with: "+").replacing("_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: String(b)).flatMap { try? JSONDecoder().decode(Claims.self, from: $0) }
    }
}

/// The access token, shared with requests that are made off the main thread.
final class Bearer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    var token: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
