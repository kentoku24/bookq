import Foundation

/// Generation counter for credential-bearing API clients.
///
/// The app rebuilds its API client on every server switch and login, while
/// the token box it reads Bearer tokens from is shared. A client built for
/// the previous server or account can still be in a request, a 202 retry
/// loop or a 401 refresh when that happens; if it kept reading the shared
/// box it would carry the replacement session's token to the old server,
/// or write the previous account's data under the new one.
///
/// Each client holds a `Lease`. `advance()` starts a new scope and makes
/// every earlier lease stale; a stale lease never attaches a credential or
/// starts a refresh again.
///
/// `Lease.withCurrent` runs its body under the same lock `advance()` takes,
/// so "is this lease still current?" and "read the token" are one step —
/// once `advance()` has returned, nothing installed afterwards can be read
/// through an older lease. The body must not call back into the scope
/// (the lock is not reentrant).
public final class CredentialScope: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0

    public init() {}

    /// Starts a new scope; every lease handed out before becomes stale.
    @discardableResult
    public func advance() -> Lease {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return Lease(scope: self, generation: generation)
    }

    /// The lease of the scope that is current now (does not advance).
    public var current: Lease {
        lock.lock()
        defer { lock.unlock() }
        return Lease(scope: self, generation: generation)
    }

    fileprivate func ifCurrent<T>(_ g: Int, _ body: () throws -> T) rethrows -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard g == generation else { return nil }
        return try body()
    }

    public struct Lease: Sendable {
        fileprivate let scope: CredentialScope
        public let generation: Int

        /// Whether no `advance()` happened since this lease was issued.
        public var isCurrent: Bool { scope.ifCurrent(generation) { true } ?? false }

        /// Runs `body` only while this lease is current and returns its
        /// result; nil when the lease is stale. The check and the body are
        /// atomic with respect to `advance()`.
        public func withCurrent<T>(_ body: () throws -> T) rethrows -> T? {
            try scope.ifCurrent(generation, body)
        }
    }
}
