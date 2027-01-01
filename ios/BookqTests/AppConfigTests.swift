import XCTest
@testable import Bookq

/// AppConfig URL policy — review fix: bearer tokens ride on every API
/// call, so plaintext http is only acceptable for loopback dev servers.
@MainActor
final class AppConfigTests: XCTestCase {
    private let key = "serverURL"

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: key)
    }

    private func config(_ s: String) -> AppConfig {
        let c = AppConfig()
        c.serverURLString = s
        return c
    }

    func testHTTPSAccepted() {
        XCTAssertEqual(config("https://bookq.tail-x.ts.net").baseURL?.scheme,
                       "https")
        XCTAssertEqual(config("bookq.tail-x.ts.net").baseURL?.scheme,
                       "https")   // scheme-less defaults to https
    }

    /// Remote http is rejected — the token would travel in cleartext.
    func testRemoteHTTPRejected() {
        XCTAssertNil(config("http://bookq.tail-x.ts.net").baseURL)
        XCTAssertNil(config("http://192.168.1.10:8080").baseURL)
        XCTAssertNil(config("http://10.0.0.5").baseURL)
    }

    /// Loopback stays allowed for local dev servers.
    func testLoopbackHTTPAllowed() {
        XCTAssertEqual(config("http://localhost:8099").baseURL?.host,
                       "localhost")
        XCTAssertEqual(config("http://127.0.0.1:8080").baseURL?.host,
                       "127.0.0.1")
        XCTAssertEqual(config("http://[::1]:8080").baseURL?.host, "::1")
    }

    func testGarbageRejected() {
        XCTAssertNil(config("").baseURL)
        XCTAssertNil(config("ftp://x").baseURL)
    }

    func testBrowseSortPersistsAndFallsBackToTitle() {
        let key = "browseSort"
        let before = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(AppConfig().sort, .title)
        AppConfig().sort = .read
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "read")
        XCTAssertEqual(AppConfig().sort, .read)
        UserDefaults.standard.set("zzz", forKey: key)
        XCTAssertEqual(AppConfig().sort, .title)
    }

    func testRoomLimitPersistsAndFallsBackToFour() {
        let key = AppConfig.keptGigabytesKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(AppConfig().keptGigabytes, 4)
        XCTAssertEqual(AppConfig().keptBytes, 4_000_000_000)
        AppConfig().keptGigabytes = 8
        XCTAssertEqual(AppConfig().keptGigabytes, 8)
        XCTAssertEqual(AppConfig().keptBytes, 8_000_000_000)
        for stored in [3, 0, -1, 64] {
            UserDefaults.standard.set(stored, forKey: key)
            XCTAssertEqual(AppConfig().keptGigabytes, 4, "\(stored)")
        }
        XCTAssertEqual(AppConfig.keptGigabytesChoices, [1, 2, 4, 8, 16, 32])
    }
}
