import Foundation
import XCTest
@testable import BookqCore

/// Credential scope (API client generations), credential origins, and the
/// launch-time decision about a stored token pair.
final class CredentialScopeTests: XCTestCase {

    // MARK: - CredentialScope

    func testAdvanceMakesEarlierLeasesStale() {
        let scope = CredentialScope()
        let first = scope.advance()
        XCTAssertTrue(first.isCurrent)
        let second = scope.advance()
        XCTAssertFalse(first.isCurrent)
        XCTAssertTrue(second.isCurrent)
        XCTAssertGreaterThan(second.generation, first.generation)
    }

    func testCurrentDoesNotAdvance() {
        let scope = CredentialScope()
        let lease = scope.advance()
        XCTAssertEqual(scope.current.generation, lease.generation)
        XCTAssertTrue(lease.isCurrent)
    }

    func testWithCurrentRunsBodyOnlyWhileCurrent() {
        let scope = CredentialScope()
        let lease = scope.advance()
        XCTAssertEqual(lease.withCurrent { "token" }, "token")
        scope.advance()
        var ran = false
        let r: String? = lease.withCurrent { ran = true; return "token" }
        XCTAssertNil(r)
        XCTAssertFalse(ran, "a stale lease must not even read the credential")
    }

    /// An optional body result keeps "stale" (outer nil) apart from
    /// "current, but no token" (inner nil).
    func testWithCurrentKeepsStaleApartFromNoToken() {
        let scope = CredentialScope()
        let lease = scope.advance()
        switch lease.withCurrent({ nil as String? }) {
        case .some(.none): break
        default: XCTFail("a current lease with no token must read as .some(nil)")
        }
        scope.advance()
        switch lease.withCurrent({ nil as String? }) {
        case .none: break
        default: XCTFail("a stale lease must read as nil")
        }
    }

    /// The property the API client relies on: a credential installed after
    /// `advance()` returned can never be read through an older lease.
    /// Writers advance, then install a value tagged with the new
    /// generation; readers holding any lease must only ever see values
    /// from their own generation or earlier.
    func testOlderLeaseNeverReadsLaterCredential() {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var v = 0
            var value: Int {
                get { lock.lock(); defer { lock.unlock() }; return v }
                set { lock.lock(); v = newValue; lock.unlock() }
            }
        }
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var v = false
            func set() { lock.lock(); v = true; lock.unlock() }
            var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
        }
        let scope = CredentialScope()
        let installed = Box()
        let violated = Flag()
        installed.value = scope.advance().generation
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for _ in 0..<2_000 {
                if worker == 0 {
                    installed.value = scope.advance().generation
                } else {
                    let lease = scope.current
                    if let seen = lease.withCurrent({ installed.value }),
                       seen > lease.generation {
                        violated.set()
                    }
                }
            }
        }
        XCTAssertFalse(violated.isSet)
    }

    // MARK: - CredentialOrigin

    func testOriginSpellsOutDefaultPorts() {
        XCTAssertEqual(CredentialOrigin(URL(string: "https://bookq.example.ts.net")!)?.serialized,
                       "https://bookq.example.ts.net:443")
        XCTAssertEqual(CredentialOrigin(URL(string: "http://127.0.0.1:8080")!)?.serialized,
                       "http://127.0.0.1:8080")
        XCTAssertEqual(CredentialOrigin(URL(string: "http://localhost")!)?.port, 80)
    }

    func testOriginIgnoresCasePathAndQuery() {
        let a = CredentialOrigin(URL(string: "HTTPS://Lib.Example:443/view/a%20b.jpg?w=800")!)
        let b = CredentialOrigin(URL(string: "https://lib.example")!)
        XCTAssertNotNil(a)
        XCTAssertEqual(a, b)
    }

    func testOriginDiffersByHostPortAndScheme() {
        let base = CredentialOrigin(URL(string: "https://a.example")!)
        XCTAssertNotEqual(base, CredentialOrigin(URL(string: "https://b.example")!))
        XCTAssertNotEqual(base, CredentialOrigin(URL(string: "https://a.example:8443")!))
        XCTAssertNotEqual(base, CredentialOrigin(URL(string: "http://a.example")!))
    }

    func testOriginRejectsNonHTTPAndHostless() {
        XCTAssertNil(CredentialOrigin(URL(string: "bookq://config?server=x")!))
        XCTAssertNil(CredentialOrigin(URL(string: "file:///tmp/x")!))
        XCTAssertNil(CredentialOrigin(URL(string: "/relative/path")!))
    }

    // MARK: - CredentialRestore

    private let here = CredentialOrigin(URL(string: "https://here.example")!)!

    func testRestoreKeepsPairMintedHere() {
        XCTAssertEqual(CredentialRestore.decide(stored: "https://here.example:443",
                                                current: here, allowUnbound: false),
                       .keep)
    }

    func testRestoreDiscardsPairMintedElsewhere() {
        XCTAssertEqual(CredentialRestore.decide(stored: "https://old.example:443",
                                                current: here, allowUnbound: true),
                       .discard)
    }

    func testRestoreBindsLegacyPairOnlyWithoutOverride() {
        XCTAssertEqual(CredentialRestore.decide(stored: nil, current: here,
                                                allowUnbound: true), .bind)
        XCTAssertEqual(CredentialRestore.decide(stored: nil, current: here,
                                                allowUnbound: false), .discard)
    }

    func testRestoreDiscardsWithoutServer() {
        XCTAssertEqual(CredentialRestore.decide(stored: "https://here.example:443",
                                                current: nil, allowUnbound: true),
                       .discard)
        XCTAssertEqual(CredentialRestore.decide(stored: nil, current: nil,
                                                allowUnbound: true), .discard)
    }
}
