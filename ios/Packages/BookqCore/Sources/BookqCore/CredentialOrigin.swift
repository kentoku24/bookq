import Foundation

/// The server a credential belongs to: scheme, host and effective port
/// (the RFC 6454 origin — path and query are not part of it).
///
/// Access and refresh tokens are minted by one bookq server. The app keeps
/// the stored pair bound to that origin, refreshes it only against that
/// origin, and the API client never attaches its Bearer to a URL outside
/// its own origin — a server switch can't carry one server's token to
/// another.
public struct CredentialOrigin: Hashable, Sendable {
    public let scheme: String
    public let host: String
    public let port: Int

    /// nil for URLs without a host, and for schemes other than http/https
    /// (the only ones the app sends credentials over).
    public init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }
        let defaultPort: Int
        switch scheme {
        case "https": defaultPort = 443
        case "http": defaultPort = 80
        default: return nil
        }
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? defaultPort
    }

    /// The form persisted with the token pair — `scheme://host:port`, port
    /// always spelled out so `https://h` and `https://h:443` match.
    public var serialized: String { "\(scheme)://\(host):\(port)" }
}

/// What to do with a token pair found in storage at launch. `@frozen`: the
/// module is built with library evolution, and the app's switch must stay
/// exhaustive without an `@unknown default` that would have to guess.
@frozen
public enum CredentialRestore: Equatable, Sendable {
    /// The pair was minted by the server the app points at.
    case keep
    /// A pair saved before origins were recorded: adopt it for the current
    /// server (every server switch has always logged out, so it can only
    /// belong to the stored server).
    case bind
    /// The pair belongs to another server, or nothing proves it belongs
    /// here — drop it instead of sending it.
    case discard

    /// `stored` is the persisted `CredentialOrigin.serialized` (nil for a
    /// pre-origin pair), `current` the server the app points at now.
    /// `allowUnbound` is false when this launch overrides the stored
    /// server URL (`-serverURL` / `BOOKQ_SERVER_URL`): a pre-origin pair
    /// then can't be attributed to either server.
    public static func decide(stored: String?, current: CredentialOrigin?,
                              allowUnbound: Bool) -> CredentialRestore {
        guard let current else { return .discard }
        guard let stored else { return allowUnbound ? .bind : .discard }
        return stored == current.serialized ? .keep : .discard
    }
}
