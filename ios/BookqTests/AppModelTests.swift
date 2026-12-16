import XCTest
@testable import Bookq

/// AppModel session-death routing — `sessionDidExpire` drops only a live
/// Ready session to Login (Android `sessionExpired` parity). No network:
/// `didLogin()` reaches `.ready` through local state only.
@MainActor
final class AppModelTests: XCTestCase {

    /// The test host shares the simulator's standard defaults: a server
    /// URL persisted by an earlier app run (`-serverURL` is written
    /// through) would otherwise give every `AppModel()` here a live API
    /// and a background `boot()`.
    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
    }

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

    /// `-uitestReset` also drops every reader preference — a test that
    /// flips the reading direction must not turn the next test's tap
    /// zones around. Only the `bookq.reader.` prefix goes.
    func testUITestResetWipesReaderPreferences() {
        let suite = "AppModelTests.readerPrefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ltr", forKey: "bookq.reader.direction")
        defaults.set(false, forKey: "bookq.reader.keepScreenOn")
        defaults.set("white", forKey: "bookq.reader.background")
        defaults.set("kept", forKey: "bookq.readerNotes")
        AppModel.wipeUITestState(in: defaults)
        for key in ["bookq.reader.direction", "bookq.reader.keepScreenOn",
                    "bookq.reader.background"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        XCTAssertEqual(defaults.string(forKey: "bookq.readerNotes"), "kept",
                       "a key outside the prefix must survive")
    }

    /// The image cache is scoped exactly like offline/progress:
    /// "host|email", port dropped, "anon" for unknown parts.
    func testImageScopeIsHostAndEmail() {
        XCTAssertEqual(
            AppModel.imageScope(baseURL: URL(string: "https://lib.example:8443"),
                                email: "a@b.c"),
            "lib.example|a@b.c")
        XCTAssertEqual(AppModel.imageScope(baseURL: nil, email: nil), "anon|anon")
    }

    /// No server → no API → nothing to configure (and no purge).
    func testSyncImageScopeWithoutAPIIsNoOp() {
        let model = AppModel()
        XCTAssertNil(model.api)
        XCTAssertFalse(model.syncImageScope())
    }

    /// spec §6: offline (the machine starts .offline) and nothing
    /// downloaded → the open is refused with a notice, no cover.
    func testOpenWorkOfflineUnreadableShowsNotice() {
        let model = AppModel()
        model.openWork("Series/vol1")
        XCTAssertNil(model.openReader)
        XCTAssertEqual(model.notice, "オフラインのため読めません")
    }

    /// The presentation host's report is kept so a LibraryStore built
    /// later (server switch while reading) starts suspended too.
    func testReaderPresentedFlagAndSoloClose() {
        let model = AppModel()
        model.setReaderPresented(true)
        XCTAssertTrue(model.isReaderPresented)
        model.openReader = .solo(path: "Other", fromStart: false)
        model.closeSoloReader()
        XCTAssertNil(model.openReader)
        model.setReaderPresented(false)
        XCTAssertFalse(model.isReaderPresented)
    }

    /// Session death keeps the solo reader for re-presentation after
    /// re-login — as a resume, never as another "read from the start",
    /// which would reopen at page 0 and overwrite the saved position.
    func testSessionExpiryTurnsFromStartIntoResume() {
        let model = AppModel()
        model.didLogin()
        model.openReader = .solo(path: "Series/vol1", fromStart: true)
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .login)
        XCTAssertEqual(model.openReader, .solo(path: "Series/vol1", fromStart: false))
    }

    /// The 同期中 banner re-entry uses an epoch no snapshot can carry.
    func testReenterPairedReaderClearsSuppression() {
        let model = AppModel()
        model.reenterPairedReader()
        XCTAssertEqual(model.pairSuppressedEpoch, -1)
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
}
