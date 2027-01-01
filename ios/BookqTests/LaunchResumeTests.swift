import BookqCore
import Combine
import XCTest
@testable import Bookq

/// The first `boot()` of a process opens the book being read by itself,
/// from what the device keeps alone, and the reader never crosses over to
/// another account or server. Nothing listens on the discard port, so no
/// request reaches a real server and every probe fails at once.
@MainActor
final class LaunchResumeTests: XCTestCase {
    private static let server = "http://127.0.0.1:9"
    private static let me = "launch-resume@bookq.test"
    private static let owner = "launch-resume-owner"
    private static let book = "Series/vol1"

    /// UserDefaults keys and files a test left on the device.
    private var keys: [String] = []
    private var files: [URL] = []

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
        removeSavedHiddenList()
    }

    override func tearDown() async throws {
        for key in keys + ["serverURL"] { UserDefaults.standard.removeObject(forKey: key) }
        for file in files { try? FileManager.default.removeItem(at: file) }
        removeSavedHiddenList()
    }

    // MARK: - What the device keeps

    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    private static var lastOwner: URL { support.appendingPathComponent("visibility/last-owner.txt") }
    private static var hiddenList: URL { support.appendingPathComponent("visibility/\(owner).json") }

    private func removeSavedHiddenList() {
        for file in [Self.lastOwner, Self.hiddenList] { try? FileManager.default.removeItem(at: file) }
    }

    private static func pair(_ account: String) -> TokenPair {
        let payload = Data(#"{"sub":"\#(account)","name":"T","exp":4102444800}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        return TokenPair(.init(access_token: "e30.\(payload).sig", token_type: "Bearer",
                               expires_in: 3600, refresh_token: "r"))
    }

    /// An app about to boot on a device that keeps `Series/vol1`, read up
    /// to its second page of three, the tree it is in, and the hidden list
    /// (`hidden` nil: none kept). `damaged`: the server could not open the
    /// file of vol1, so the tree has it without a page.
    private func app(server: String = LaunchResumeTests.server,
                     account: String? = LaunchResumeTests.me,
                     hidden: [String]? = [], damaged: Bool = false) throws -> AppModel {
        let model = AppModel()
        model.config.serverURLString = server
        if let account { model.auth.testSeed(Self.pair(account), origin: model.config.baseURL) }

        let scope = AppModel.imageScope(baseURL: model.config.baseURL, email: account)
        keys.append(ReadingProgressStore.storageKey(scope: scope))
        ReadingProgressStore(scopeProvider: { scope })
            .mergeRemote(path: Self.book, page: 1, total: 3, ts: 1000)

        struct Kept: Encodable {
            struct Snapshot: Encodable { var tree: [TreeNode]; var generation: Int }
            var snapshot: Snapshot
        }
        let pages = (0..<3).map { TreeNode(name: "p\($0).jpg", type: "image") }
        let tree = [TreeNode(name: "Series", type: "folder", children: [
            TreeNode(name: "vol1", type: "folder", children: damaged ? [] : pages,
                     archive: damaged ? true : nil),
            TreeNode(name: "vol2", type: "folder", children: pages),
        ])]
        let file = Self.support.appendingPathComponent(
            LibraryStore.snapshotFileName(host: model.config.baseURL?.host))
        files.append(file)
        try FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try JSONEncoder().encode(Kept(snapshot: .init(tree: tree, generation: 1))).write(to: file)

        if let hidden {
            model.visibility.testApply(owner: Self.owner, revision: 1, roots: hidden)
        }
        model.configureAPI()
        XCTAssertEqual(model.progress.entries[Self.book]?.page, 1)
        return model
    }

    private static let resumed = ReaderPresentation.solo(path: book, fromStart: false)

    /// The app after a launch that opened the book.
    private func appReading() async throws -> AppModel {
        let model = try app()
        await model.boot()
        XCTAssertEqual(model.openReader, Self.resumed)
        return model
    }

    // MARK: - Opening

    /// The book the app opens by itself begins as deep in a long page as this
    /// account left it. Before anyone is signed in there are no notes.
    func testOpensALongPageWhereItWasLeft() async throws {
        let scope = AppModel.imageScope(baseURL: URL(string: Self.server), email: Self.me)
        keys.append("\(StripDepthStore.storagePrefix):\(scope)")
        StripDepthStore(scope: scope).keep(0.5, leaf: Self.book, page: "p1.jpg")

        let model = try app()
        await model.boot()
        XCTAssertEqual(model.openReader, Self.resumed)
        let api = try XCTUnwrap(model.api)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchResumeTests-\(UUID().uuidString)")
        files.append(root)
        let pipeline = ImagePipeline(diskRoot: root, memoryLimitBytes: 1 << 20, aspectRatioFile: nil)
        pipeline.recordPixelSize(CGSize(width: 400, height: 6000),
                                 for: api.pageURL(folder: Self.book, name: "p1.jpg", original: false),
                                 generation: pipeline.aspectRatioGeneration)
        // As `ReaderScreen` makes it.
        let session = ReaderSession(
            path: Self.book,
            deps: .init(api: api, tree: model.library?.tree ?? [], progress: model.progress,
                        offline: model.offline, originalImages: false, external: nil,
                        pipeline: pipeline, stripDepths: model.stripDepths),
            prefs: .shared, startFromBeginning: false)
        await session.load(viewport: CGSize(width: 402, height: 874))
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertEqual(session.strips.depth, 0.5)
        session.close()

        model.auth.logout()
        XCTAssertNil(model.stripDepths)
    }

    func testOpensBeforeTheServerAnswers() async throws {
        let model = try app()
        var atReady: (reader: ReaderPresentation?, online: OnlineStatusStore.State)?
        let watch = model.$phase.sink { [unowned model] phase in
            if phase == .ready, atReady == nil {
                atReady = (model.openReader, model.online.state)
            }
        }
        await model.boot()
        watch.cancel()
        let seen = try XCTUnwrap(atReady, "boot never got to .ready")
        XCTAssertEqual(seen.reader, .solo(path: "Series/vol1", fromStart: false))
        XCTAssertEqual(seen.online, .offline)
        XCTAssertNotNil(model.bootError, "the server must not have answered")
    }

    func testOpensOnlyOnTheFirstBoot() async throws {
        let model = try await appReading()
        model.closeSoloReader()
        await model.boot()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    func testSigningInDoesNotOpenABook() throws {
        let model = try app()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    func testStaysOnTheShelfWhenItCannotJudge() async throws {
        let noServer = try app(server: "")
        await noServer.boot()
        XCTAssertEqual(noServer.phase, .onboarding)
        XCTAssertNil(noServer.openReader, "no server")

        let signedOut = try app(account: nil)
        await signedOut.boot()
        XCTAssertEqual(signedOut.phase, .ready)
        XCTAssertNil(signedOut.openReader, "nobody signed in")

        removeSavedHiddenList()
        let unknown = try app(hidden: nil)
        XCTAssertFalse(unknown.visibility.hasSnapshot)
        await unknown.boot()
        XCTAssertEqual(unknown.phase, .ready)
        XCTAssertNil(unknown.openReader, "no hidden list")
    }

    /// A list saved before its account was recorded may be someone else's,
    /// who hid nothing.
    func testAHiddenListOfAnUnknownAccountIsNotEnough() async throws {
        try FileManager.default.createDirectory(
            at: Self.hiddenList.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"v":1,"owner":"\#(Self.owner)","revision":1,"hiddenRoots":[]}"#.utf8)
            .write(to: Self.hiddenList)
        try Data(Self.owner.utf8).write(to: Self.lastOwner)
        let model = try app(hidden: nil)
        XCTAssertTrue(model.visibility.hasSnapshot, "the list was not restored")
        await model.boot()
        XCTAssertNil(model.openReader)
    }

    func testHiddenBookIsNotOpened() async throws {
        let model = try app(hidden: ["Series"])
        await model.boot()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    /// Nobody asked for it, so nothing is said either.
    func testADamagedBookIsNotOpened() async throws {
        let model = try app(damaged: true)
        await model.boot()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
        XCTAssertNil(model.notice)
    }

    func testTheBookReadBeforeADamagedOneIsOpened() async throws {
        let model = try app(damaged: true)
        model.progress.mergeRemote(path: "Series/vol2", page: 1, total: 3, ts: 500)
        await model.boot()
        XCTAssertEqual(model.openReader, .solo(path: "Series/vol2", fromStart: false))
        XCTAssertNil(model.notice)
    }

    /// Its last two pages were on screen together: the saved page alone
    /// looks one short of the end.
    func testABookFinishedOnASpreadIsNotOpened() async throws {
        let model = try app()
        model.progress.record(path: Self.book, page: 1, total: 3, lastVisible: 2)
        XCTAssertEqual(model.progress.entries[Self.book],
                       .init(page: 1, total: 3, ts: 1000, lastVisible: 2, unsent: false))
        await model.boot()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    func testSavedPairKeepsTheShelf() async throws {
        let model = try app()
        let key = model.pair.savedMemberKey
        keys.append(key)
        UserDefaults.standard.set(try JSONEncoder().encode(PairStore.Member(
            sessionId: "s", memberId: "m", role: "leader", resumeToken: "t", trust: nil)), forKey: key)
        await model.boot()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    /// The seat of an earlier version names no account: it is removed, and
    /// decides nothing before that.
    func testASeatOfAnEarlierVersionDoesNotKeepTheShelf() async throws {
        let old = "bookq.pairSync.v1.127.0.0.1"
        keys.append(old)
        UserDefaults.standard.set(try JSONEncoder().encode(PairStore.Member(
            sessionId: "s", memberId: "m", role: "leader", resumeToken: "t", trust: nil)), forKey: old)
        _ = try await appReading()
        XCTAssertNil(UserDefaults.standard.data(forKey: old))
    }

    // MARK: - Another account, another server

    /// The session ends the way `AuthManager` ends it: the user is cleared
    /// first, the app is told after.
    private func expire(_ model: AppModel) {
        model.auth.logout()
        model.auth.onSessionExpired?()
        XCTAssertEqual(model.phase, .login)
        XCTAssertEqual(model.openReader, Self.resumed)
    }

    func testSameAccountReturnsToTheBook() async throws {
        let model = try await appReading()
        expire(model)
        model.auth.testSeed(Self.pair(Self.me))
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.openReader, Self.resumed)
    }

    func testAnotherAccountDoesNotSeeTheBook() async throws {
        let model = try await appReading()
        expire(model)
        model.auth.testSeed(Self.pair("someone-else@bookq.test"))
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.openReader)
    }

    /// A book the user opened goes the same way, also when it was opened
    /// from its start: the expiry rewrites that request with nobody signed in.
    func testAnotherAccountDoesNotSeeABookOpenedByHand() async throws {
        let model = try await appReading()
        model.closeSoloReader()
        model.openReader = .solo(path: Self.book, fromStart: true)
        expire(model)
        model.auth.testSeed(Self.pair("someone-else@bookq.test"))
        model.didLogin()
        XCTAssertNil(model.openReader)
    }

    /// The app after its reader led on to vol2 (`openBook`) and `account`
    /// signed in once the session had expired.
    private func appLedOn(thenSignedInAs account: String) async throws -> AppModel {
        let model = try await appReading()
        model.online.reportSuccess()
        XCTAssertTrue(model.openBook(
            ReaderHop(path: "Series/vol2", back: .init(path: Self.book, page: 1))))
        model.auth.logout()
        model.auth.onSessionExpired?()
        XCTAssertEqual(model.phase, .login)
        XCTAssertEqual(model.openReader, .solo(path: "Series/vol2", fromStart: false))
        model.auth.testSeed(Self.pair(account))
        model.didLogin()
        return model
    }

    /// It is still the reader of whoever opened the first book.
    func testSameAccountReturnsToTheBookTheReaderLedTo() async throws {
        let model = try await appLedOn(thenSignedInAs: Self.me)
        XCTAssertEqual(model.openReader, .solo(path: "Series/vol2", fromStart: false))
        XCTAssertEqual(model.takeReaderHop(to: "Series/vol2")?.back?.path, Self.book)
    }

    /// Nor the way back from it.
    func testAnotherAccountDoesNotSeeTheBookTheReaderLedTo() async throws {
        let model = try await appLedOn(thenSignedInAs: "someone-else@bookq.test")
        XCTAssertNil(model.openReader)
        XCTAssertNil(model.takeReaderHop(to: "Series/vol2"))
    }

    /// The page the way back promised was for that one opening: whoever signs
    /// in again after it goes on from where the reading has got to since.
    func testThePromisedPageIsNotOpenedAgainAfterASignIn() async throws {
        let model = try await appReading()
        model.online.reportSuccess()
        XCTAssertTrue(model.openBook(ReaderHop(path: "Series/vol2", page: 2)))
        XCTAssertEqual(model.takeReaderHop(to: "Series/vol2")?.page, 2)
        model.auth.logout()
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .login)
        model.auth.testSeed(Self.pair(Self.me))
        model.didLogin()
        XCTAssertEqual(model.openReader, .solo(path: "Series/vol2", fromStart: false))
        XCTAssertNil(model.takeReaderHop(to: "Series/vol2"))
    }

    /// A tap that reaches a reader on its way out opens nothing.
    func testAClosedReaderLeadsNowhere() async throws {
        let model = try await appReading()
        model.online.reportSuccess()
        XCTAssertEqual(model.library?.canOffer("Series/vol2"), true)
        model.closeSoloReader()
        XCTAssertFalse(model.openBook(ReaderHop(path: "Series/vol2")))
        XCTAssertNil(model.openReader)
    }

    func testAnotherServerDoesNotSeeTheBook() async throws {
        let model = try await appReading()
        // Set by the first boot; the wait below is for the next one's.
        model.bootError = nil
        model.config.serverURLString = "http://localhost:9"
        model.serverURLChanged()
        XCTAssertNil(model.openReader)
        // Nor does the boot that follows open one.
        let probed = await eventually { model.bootError != nil }
        XCTAssertTrue(probed)
        XCTAssertNil(model.openReader)
    }
}
