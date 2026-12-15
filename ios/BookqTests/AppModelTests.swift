import XCTest
@testable import Bookq

/// AppModel session-death routing — `sessionDidExpire` drops only a live
/// Ready session to Login (Android `sessionExpired` parity). No network:
/// `didLogin()` reaches `.ready` through local state only.
@MainActor
final class AppModelTests: XCTestCase {

    /// No server URL → init stays `.onboarding`; session death is a no-op.
    func testSessionDidExpireIgnoredOutsideReady() {
        let model = AppModel()
        XCTAssertEqual(model.phase, .onboarding)
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .onboarding)
    }

    /// `.ready` → `.login` on definitive session death.
    func testSessionDidExpireFlipsReadyToLogin() {
        let model = AppModel()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .login)
    }

    /// The wiring init installs — `auth.onSessionExpired` must actually
    /// reach `sessionDidExpire` (calling the method directly can't catch
    /// a missing/broken closure).
    func testOnSessionExpiredCallbackDropsReadyToLogin() {
        let model = AppModel()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        model.auth.onSessionExpired?()
        XCTAssertEqual(model.phase, .login)
    }


    /// Media namespaces key on endpoint+account, never on the rotating
    /// credential itself. The explicit port is significant: two dev servers
    /// on one host must not share compressed bytes.
    func testMediaScopeUsesEndpointAndAccount() {
        let a = AppModel.mediaScope(
            baseURL: URL(string: "http://example.com:8080")!, email: "u@x")
        let same = AppModel.mediaScope(
            baseURL: URL(string: "http://example.com:8080")!, email: "u@x")
        let otherPort = AppModel.mediaScope(
            baseURL: URL(string: "http://example.com:8081")!, email: "u@x")
        let otherUser = AppModel.mediaScope(
            baseURL: URL(string: "http://example.com:8080")!, email: "v@x")
        XCTAssertEqual(a, same)
        XCTAssertNotEqual(a, otherPort)
        XCTAssertNotEqual(a, otherUser)
    }

    /// `-uitestReset` wipe — progress (all scopes), pair-sync snapshots
    /// and layout prefs go; `serverURL` (re-injected per launch) stays.
    func testUITestResetWipesPersistedKeys() {
        let suite = "AppModelTests.uitestReset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("x", forKey: "bookq_progress_v1")
        defaults.set("x", forKey: "bookq_progress_v1:host|a@b.c")
        defaults.set("x", forKey: "bookq.pairSync.v1.example.com")
        defaults.set(true, forKey: "originalImages")
        defaults.set("list", forKey: "browseLayout")
        defaults.set("http://localhost:8080", forKey: "serverURL")
        AppModel.wipeUITestState(in: defaults)
        for key in ["bookq_progress_v1", "bookq_progress_v1:host|a@b.c",
                    "bookq.pairSync.v1.example.com", "originalImages",
                    "browseLayout"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        XCTAssertEqual(defaults.string(forKey: "serverURL"),
                       "http://localhost:8080")
    }

    /// `-uitestReset` must not leave last-known tree snapshots behind:
    /// repeated measurement launches otherwise turn a cold-start scenario
    /// into a mixed cold/warm population.
    func testUITestResetWipesTreeSnapshots() throws {
        let suite = "AppModelTests.uitestResetTree.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uitest-app-support-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let snapshot = dir.appendingPathComponent("tree-example.test.json")
        let unrelated = dir.appendingPathComponent("treekeeper.json")
        try Data("{}".utf8).write(to: snapshot)
        try Data("{}".utf8).write(to: unrelated)

        AppModel.wipeUITestState(in: defaults, applicationSupport: dir)

        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    /// `-uitestReset` also clears Documents/ — offline download scopes
    /// (`works.json` + files) live there, outside UserDefaults.
    func testUITestResetWipesOfflineDownloads() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uitest-wipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scope = dir.appendingPathComponent("127.0.0.1%3A8080|user")
        try FileManager.default.createDirectory(
            at: scope.appendingPathComponent("nested"),
            withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: scope.appendingPathComponent("works.json"))
        try Data("img".utf8).write(
            to: scope.appendingPathComponent("nested/p00.jpg"))
        AppModel.wipeUITestOfflineDownloads(in: dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: dir.path), [])
    }

    /// Re-login can happen while the connectivity machine is still online:
    /// the login response itself proved reachability, so there is no fresh
    /// offline→online edge after `didLogin()` rebuilds the API/LibraryStore.
    /// The rebuilt library must still enter its recovery load; otherwise the
    /// user returns to a snapshot that never reconciles with the server.
    func testDidLoginWhileOnlineStartsRecoveryForRebuiltLibrary() async {
        let model = AppModel()
        let oldServer = model.config.serverURLString
        defer { model.config.serverURLString = oldServer }
        model.config.serverURLString = "http://127.0.0.1:9"
        model.configureAPI()
        model.online.reportSuccess()

        model.didLogin()

        var observedLoad = false
        for _ in 0..<100 {
            if model.library?.loading == true || model.library?.error != nil {
                observedLoad = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(observedLoad,
                      "rebuilt library never started online recovery after re-login")
    }

    /// Boot probe classification — the detached startup network leg must
    /// preserve the same three-way routing as the previous inline probe:
    /// a good version response continues boot, 401 routes to login, and a
    /// transport failure leaves the offline-first ready screen intact.
    func testBootProbeClassifiesLoadedUnauthorizedAndFailure() async {
        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["version": "test", "sha": "abc"])
        }
        var result = await AppModel.probeBootVersion(api: StubURLProtocol.api())
        XCTAssertEqual(result, .loaded)

        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 401) }
        result = await AppModel.probeBootVersion(api: StubURLProtocol.api())
        XCTAssertEqual(result, .unauthorized)

        StubURLProtocol.reset()
        StubURLProtocol.failWith = .cannotConnectToHost
        result = await AppModel.probeBootVersion(api: StubURLProtocol.api())
        if case .failed(let message) = result {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("expected transport failure, got \(result)")
        }
        StubURLProtocol.reset()
    }

}
