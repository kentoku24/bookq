import BookqCore
import Combine
import XCTest
@testable import Bookq

/// Launch resume (#762): the first `boot()` of a process opens the book
/// from local state (positions, tree snapshot, hidden-root snapshot)
/// before the server answers; later boots, sign-ins, other accounts and
/// other servers stay on the shelf.
@MainActor
final class LaunchResumeTests: XCTestCase {
    private static let serverURL = "http://127.0.0.1:9"
    private static let host = "127.0.0.1"
    private static let sameSub = "reader-one@bookq.local"
    private static let otherSub = "reader-two@bookq.local"

    private static let treeJSON: [[String: Any]] = [
        ["name": "Series", "type": "folder", "children": [
            ["name": "vol1", "type": "folder", "children": [
                ["name": "p00.jpg", "type": "image"],
                ["name": "p01.jpg", "type": "image"],
                ["name": "p02.jpg", "type": "image"],
            ]],
        ]],
    ]

    private static let rootImagesTreeJSON: [[String: Any]] = [
        ["name": "r00.jpg", "type": "image"],
        ["name": "r01.jpg", "type": "image"],
        ["name": "r02.jpg", "type": "image"],
    ]

    override func setUp() async throws {
        wipeState()
        KeychainStore.delete(account: AuthManager.keychainAccount)
    }

    override func tearDown() async throws {
        KeychainStore.delete(account: AuthManager.keychainAccount)
        wipeState()
    }

    private func wipeState() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "serverURL")
        for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix(ReadingProgressStore.storagePrefix)
                || key.hasPrefix("bookq.pairSync") {
            defaults.removeObject(forKey: key)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
        try? FileManager.default.removeItem(
            at: support.appendingPathComponent(
                LibraryStore.snapshotFileName(host: Self.host)))
        try? FileManager.default.removeItem(
            at: support.appendingPathComponent("visibility"))
    }

    private static func token(sub: String) -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64(#"{"alg":"none","typ":"JWT"}"#)
        let payload = b64(#"{"sub":"\#(sub)","name":"Test","exp":4102444800}"#)
        return "\(header).\(payload).sig"
    }

    private static func pair(sub: String) -> TokenPair {
        TokenPair(TokenPairResponse(access_token: token(sub: sub),
                                    token_type: "Bearer",
                                    expires_in: 3600,
                                    refresh_token: ""),
                  origin: CredentialOrigin(URL(string: serverURL)!)?.serialized)
    }

    private static func launchOpen(_ path: String) -> ReaderPresentation {
        .solo(path: path, fromStart: false, openedAutomatically: true)
    }

    private func writeTreeSnapshot(_ tree: [[String: Any]] = LaunchResumeTests.treeJSON) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support,
                                                 withIntermediateDirectories: true)
        let env: [String: Any] = [
            "snapshot": ["tree": tree, "generation": 1],
        ]
        let data = try! JSONSerialization.data(withJSONObject: env)
        try! data.write(to: support.appendingPathComponent(
            LibraryStore.snapshotFileName(host: Self.host)))
    }

    /// Builds the C6 state: a model with `serverURL` cleared at init, a
    /// seeded token, server URL, reading positions, tree snapshot and
    /// hidden-root snapshot, then `configureAPI()`. The dead server
    /// (`127.0.0.1:9`) refuses connections — nothing real is contacted.
    @discardableResult
    private func makeModel(
        sub: String? = LaunchResumeTests.sameSub,
        setServer: Bool = true,
        seedVisibility: Bool = true,
        hiddenRoots: [String] = [],
        records: [(path: String, page: Int, total: Int)] = [("Series/vol1", 1, 3)],
        tree: [[String: Any]] = LaunchResumeTests.treeJSON,
        configure: Bool = true
    ) -> AppModel {
        let model = AppModel()
        if setServer { model.config.serverURLString = Self.serverURL }
        if let sub {
            model.auth.testSeed(Self.pair(sub: sub),
                                origin: URL(string: Self.serverURL))
        }
        if seedVisibility {
            model.visibility.testApply(owner: "owner-\(sub ?? "anon")",
                                       revision: 1, roots: hiddenRoots)
        }
        if setServer { writeTreeSnapshot(tree) }
        for record in records {
            model.progress.record(path: record.path, page: record.page,
                                  total: record.total)
        }
        if configure { model.configureAPI() }
        return model
    }

    // MARK: - C6 / C2 / C12

    /// C6: `openReader` is set before `.ready` is published, without
    /// waiting for the probe; connectivity is still offline at that point.
    func testOpensBeforeTheServerAnswers() async throws {
        let model = makeModel()
        var atReady: (open: ReaderPresentation?, online: OnlineStatusStore.State)?
        let subscription = model.$phase.dropFirst().sink { phase in
            guard phase == .ready else { return }
            atReady = (model.openReader, model.online.state)
        }
        defer { subscription.cancel() }
        await model.boot()
        XCTAssertEqual(atReady?.open, Self.launchOpen("Series/vol1"))
        XCTAssertEqual(atReady?.online, .offline)
        XCTAssertEqual(model.openReader, Self.launchOpen("Series/vol1"))
        XCTAssertEqual(model.online.state, .offline)
    }

    // MARK: - C11

    /// C11: auto-open happens only on the first `boot()`.
    func testOpensOnlyOnTheFirstBoot() async throws {
        let model = makeModel()
        await model.boot()
        XCTAssertEqual(model.openReader, Self.launchOpen("Series/vol1"))
        model.closeSoloReader()
        XCTAssertNil(model.openReader)
        await model.boot()
        XCTAssertNil(model.openReader)
    }

    /// C11: signing in never opens a book by itself.
    func testSigningInDoesNotOpenABook() async throws {
        let model = makeModel()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    // MARK: - C12

    /// C12: without a server, without sign-in, or without a hidden-root
    /// snapshot the judgement is unsafe — stay on the shelf.
    func testStaysOnTheShelfWhenItCannotJudge() async throws {
        wipeState()
        var model = makeModel(setServer: false)
        await model.boot()
        XCTAssertNil(model.openReader, "no server URL")

        wipeState()
        model = makeModel(sub: nil)
        await model.boot()
        XCTAssertNil(model.openReader, "no sign-in information")

        wipeState()
        model = makeModel(seedVisibility: false)
        XCTAssertFalse(model.visibility.hasSnapshot)
        await model.boot()
        XCTAssertNil(model.openReader, "no hidden-root snapshot")
    }

    /// C2/C12: a book under a hidden root is skipped.
    func testHiddenBookIsNotOpened() async throws {
        let model = makeModel(hiddenRoots: ["Series"])
        XCTAssertTrue(model.visibility.isHidden("Series/vol1"))
        await model.boot()
        XCTAssertNil(model.openReader)
    }

    /// Loose images at the library root have the empty work path. There is
    /// no folder node for it, but the tree snapshot already carries the
    /// exact pages the root self tile and reader use.
    func testRootLooseImagesOpenAtLaunch() async throws {
        let model = makeModel(records: [("", 1, 3)], tree: Self.rootImagesTreeJSON)
        await model.boot()
        XCTAssertEqual(model.openReader, Self.launchOpen(""))
    }

    // MARK: - C13

    /// C13: saved pair credentials keep the shelf; the pair flow resumes.
    func testSavedPairKeepsTheShelf() async throws {
        let model = makeModel()
        let member = PairStore.Member(sessionId: "session", memberId: "member",
                                      role: "leader", resumeToken: "resume",
                                      trust: "member")
        let data = try JSONEncoder().encode(member)
        UserDefaults.standard.set(data, forKey: model.pair.memberPersistKey)
        XCTAssertTrue(model.pair.hasSavedMember)
        await model.boot()
        XCTAssertNil(model.openReader)
    }

    // MARK: - C14 / C15 / C16

    /// C14: session expiry keeps the reader; the same account signing back
    /// in returns to the same book.
    func testSameAccountReturnsToTheBook() async throws {
        let model = makeModel(sub: Self.sameSub)
        await model.boot()
        XCTAssertEqual(model.openReader, Self.launchOpen("Series/vol1"))

        model.auth.logout()
        model.auth.onSessionExpired?()
        XCTAssertEqual(model.phase, .login)
        XCTAssertEqual(model.openReader, Self.launchOpen("Series/vol1"))

        model.auth.testSeed(Self.pair(sub: Self.sameSub),
                            origin: URL(string: Self.serverURL))
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.openReader, Self.launchOpen("Series/vol1"))
    }

    /// C15: another account must not see the previous account's book.
    func testAnotherAccountDoesNotSeeTheBook() async throws {
        let model = makeModel(sub: Self.sameSub)
        await model.boot()
        XCTAssertNotNil(model.openReader)

        model.auth.logout()
        model.auth.onSessionExpired?()
        XCTAssertEqual(model.phase, .login)
        model.auth.testSeed(Self.pair(sub: Self.otherSub),
                            origin: URL(string: Self.serverURL))
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    /// C16: switching servers must not show the previous server's book.
    func testAnotherServerDoesNotSeeTheBook() async throws {
        let model = makeModel()
        await model.boot()
        XCTAssertEqual(model.openReader, Self.launchOpen("Series/vol1"))

        model.config.serverURLString = "http://localhost:9"
        model.serverURLChanged()
        XCTAssertNil(model.openReader)
    }

    /// Host alone is not a server identity: two loopback ports can be
    /// different libraries. A position written while pointed at one port
    /// must not become the launch resume candidate of the other.
    func testAnotherPortDoesNotSeeTheBook() async throws {
        _ = makeModel()   // writes Series/vol1 while pointed at port 9

        let url = "http://127.0.0.1:10"
        let model = AppModel()
        model.config.serverURLString = url
        model.auth.testSeed(Self.pair(sub: Self.sameSub), origin: URL(string: url))
        model.visibility.testApply(owner: "owner-\(Self.sameSub)", revision: 1, roots: [])
        writeTreeSnapshot()
        model.configureAPI()
        await model.boot()
        XCTAssertTrue(model.progress.entries.isEmpty)
        XCTAssertNil(model.openReader)
    }
}
