import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// What is on screen when a list arrives that hides it, or when 全表示モード
/// ends: the reader and the levels close, the lists drop it, and nothing
/// is said about it.
@MainActor
final class VisibilityConcealTests: XCTestCase {
    private var dir: URL!
    private var files: [URL] = []
    private var keys: [String] = []

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws {
        for key in keys + ["serverURL"] { UserDefaults.standard.removeObject(forKey: key) }
        for file in files + [dir!] { try? FileManager.default.removeItem(at: file) }
        StubURLProtocol.reset()
    }

    private static let secret = ReaderPresentation.solo(path: "Secret/1", fromStart: false)

    /// An app without a server; its hidden list stays in the test's folder.
    private func app() -> AppModel { AppModel(visibilityCache: dir) }

    private func apply(_ roots: [String], rev: Int = 1, to model: AppModel) {
        model.visibility.testApply(owner: "o1", revision: rev, roots: roots)
    }

    func testTheOpenWorkClosesWithoutAWord() {
        var model = app()
        model.openReader = Self.secret
        apply(["Secret"], to: model)
        XCTAssertNil(model.openReader)
        XCTAssertNil(model.notice)

        model = app()
        model.openReader = Self.secret
        apply(["Other"], to: model)
        XCTAssertEqual(model.openReader, Self.secret)
        XCTAssertNil(model.notice)
    }

    func testTheOpenLevelGoesBackToAVisibleOne() {
        var model = app()
        model.navPath = [.level("Secret"), .level("Secret/sub")]
        apply(["Secret"], to: model)
        XCTAssertEqual(model.navPath, [])
        XCTAssertNil(model.notice)

        model = app()
        model.navPath = [.level("Other"), .level("Other/x")]
        apply(["Secret"], to: model)
        XCTAssertEqual(model.navPath, [.level("Other"), .level("Other/x")])
        XCTAssertNil(model.notice)

        // A folder hidden below the top: what lies above it stays.
        model = app()
        model.navPath = [.level("Other"), .level("Other/x"), .level("Other/x/y")]
        apply(["Other/x"], to: model)
        XCTAssertEqual(model.navPath, [.level("Other")])
    }

    func testShowAllKeepsTheBookOpen() {
        let model = app()
        apply([], to: model)
        model.visibility.showAll = true
        model.navPath = [.level("Secret")]
        model.openReader = Self.secret
        apply(["Secret"], rev: 2, to: model)
        XCTAssertTrue(model.visibility.showAll)
        XCTAssertEqual(model.openReader, Self.secret)
        XCTAssertEqual(model.navPath, [.level("Secret")])

        model.visibility.signedIn(to: AppModel.imageScope(baseURL: nil, email: nil))
        XCTAssertTrue(model.visibility.isHidden("Secret"), "the list was kept")
        XCTAssertNil(model.openReader)
        XCTAssertEqual(model.navPath, [])
        XCTAssertNil(model.notice)
    }

    /// Another account's list ends 全表示モード: what is open is judged by the
    /// new list, not by the one it replaces, and not while none is known.
    func testOnlyTheListThatHoldsClosesTheBook() {
        let model = app()
        apply(["Secret"], to: model)
        model.visibility.showAll = true
        model.openReader = Self.secret
        model.visibility.testApply(owner: "o2", revision: 1, roots: [])
        XCTAssertFalse(model.visibility.showAll)
        XCTAssertEqual(model.openReader, Self.secret)

        model.visibility.accountChanged()
        XCTAssertEqual(model.visibility.guardPath("Secret/1"), .pending)
        XCTAssertEqual(model.openReader, Self.secret)
    }

    /// The book that comes up by itself at launch is judged by the list the
    /// device kept. When the server's list says otherwise, it closes, and
    /// the page saved on closing brings it back neither to the shelf nor at
    /// the next launch.
    func testABookOpenedAtLaunchClosesOnceTheListArrives() async throws {
        let account = "conceal@bookq.test"
        let model = app()
        model.config.serverURLString = "http://127.0.0.1:9"   // nothing listens there
        let payload = Data(#"{"sub":"\#(account)","name":"T","exp":4102444800}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        model.auth.testSeed(TokenPair(.init(access_token: "e30.\(payload).sig", token_type: "Bearer",
                                            expires_in: 3600, refresh_token: "r")),
                            origin: model.config.baseURL)
        let scope = AppModel.imageScope(baseURL: model.config.baseURL, email: account)
        keys.append(ReadingProgressStore.storageKey(scope: scope))
        ReadingProgressStore(scopeProvider: { scope })
            .mergeRemote(path: "Secret/1", page: 1, total: 3, ts: 1000)
        try keepTree(host: model.config.baseURL?.host)
        apply([], to: model)
        model.configureAPI()
        await model.boot()
        XCTAssertEqual(model.openReader, Self.secret)

        apply(["Secret"], rev: 2, to: model)
        XCTAssertNil(model.openReader)
        XCTAssertNil(model.notice)
        model.progress.record(path: "Secret/1", page: 0, total: 3)
        XCTAssertNil(model.bookToResume)
        let library = try XCTUnwrap(model.library)
        XCTAssertTrue(ContinueShelf.items(progress: model.progress, library: library,
                                          visibility: model.visibility, isOnline: true).isEmpty)
    }

    /// Reading position, download and search results of `Secret/1` are all
    /// there; one update takes it off every list.
    func testAHiddenWorkLeavesEverySurface() async throws {
        let api = StubURLProtocol.api(host: "conceal-\(UUID().uuidString.prefix(8)).test")
        let scope = "conceal|\(UUID().uuidString)"
        keys.append(ReadingProgressStore.storageKey(scope: scope))
        try keepTree(host: api.baseURL.host)
        let visibility = VisibilityStore(apiProvider: { api }, cacheDir: dir)
        let progress = ReadingProgressStore(scopeProvider: { scope })
        let offline = OfflineStore(apiProvider: { api }, root: dir.appendingPathComponent("offline"))
        let library = LibraryStore(api: api)
        library.visibility = visibility
        library.offline = offline
        let search = SearchModel(apiProvider: { api }, localMatcher: { q, artists, tags in
            library.folderMatches(q, artists: artists, tags: tags)
        })
        visibility.testApply(owner: "o1", revision: 1, roots: [])

        for (path, ts) in [("Secret/1", 2000), ("Other", 1000)] {
            progress.mergeRemote(path: path, page: 1, total: 3, ts: ts)
            offline.testPut(.init(folder: path, pageCount: 3, cachedCount: 3, bytes: 30,
                                  thumb: nil, names: ["p0.jpg", "p1.jpg", "p2.jpg"],
                                  addedAt: 1, lastReadAt: 1))
        }
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["query": "secret", "total": 1, "results": [
                ["folder_path": "Secret/1", "folder_name": "1", "title_jp": "", "title_en": "",
                 "artist": [] as [String], "tags": [] as [String], "source": "",
                 "has_metadata": false, "total_pages": 3] as [String: Any],
            ]])
        }
        await search.search("secret")

        /// What each list holds, by path.
        func lists() -> [String: [String]] {
            let works = SearchResultsView.serverItems(search.results, in: library, visibility: visibility)
            return [
                "shelf": ContinueShelf.items(progress: progress, library: library,
                                             visibility: visibility, isOnline: true).map(\.path),
                "works": works.map(\.path),
                "folders": SearchResultsView.localItems(search.localMatches,
                                                        besides: ServerPathSet(works.map(\.path)),
                                                        in: library).map(\.path),
                "level": library.levelItems(path: "", sort: .title).map(\.path),
                "downloads": library.downloadGroups().map(\.key).sorted(),
            ]
        }
        XCTAssertEqual(lists(), [
            "shelf": ["Secret/1", "Other"], "works": ["Secret/1"], "folders": ["Secret"],
            "level": ["Other", "Secret"], "downloads": ["Other", "Secret"],
        ])
        visibility.testApply(owner: "o1", revision: 2, roots: ["Secret"])
        XCTAssertEqual(lists(), [
            "shelf": ["Other"], "works": [], "folders": [],
            "level": ["Other"], "downloads": ["Other"],
        ])
    }

    // MARK: - Questions about downloads

    /// What is asked about the download of `Secret`.
    private final class Asked: ObservableObject {
        @Published var delete: OfflineDeleteRequest?
        @Published var partial: OfflinePartialPrompt?
        var isAny: Bool { delete != nil || partial != nil }
    }

    /// Where it is asked: a list that stays, or, as the downloads do, one
    /// that goes with its last row.
    private struct Rows: View {
        @ObservedObject var asked: Asked
        let store: OfflineStore
        let goesWithItsRows: Bool
        @EnvironmentObject private var visibility: VisibilityStore

        var body: some View {
            if goesWithItsRows, !visibility.isVisible("Secret") {
                Color.black
            } else {
                Color.gray
                    .offlinePartialDialog($asked.partial, store: store)
                    .offlineDeleteConfirmation($asked.delete) { _ in }
            }
        }
    }

    /// The confirmations of a download tell the work's name or its pages.
    /// They go as soon as it is hidden, whatever told so, and do not come
    /// back with it.
    func testAQuestionAboutADownloadGoesWithItsWork() async throws {
        let offline = OfflineStore(apiProvider: { nil }, root: dir.appendingPathComponent("offline"))
        offline.testPut(.init(folder: "Secret", pageCount: 3, cachedCount: 2, bytes: 20,
                              thumb: nil, names: ["p0.jpg", "p1.jpg"], addedAt: 1, lastReadAt: 1))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let questions: [(title: String, ask: (Asked) -> Void)] = [
            ("「Secret」を削除しますか？", {
                $0.delete = .init(path: "Secret", leaves: ["Secret"], title: "Secret", bytes: 20)
            }),
            ("一部ダウンロード済み (2/3 ページ)", {
                $0.partial = .init(path: "Secret", leaves: ["Secret"])
            }),
        ]
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["owner": "o2", "revision": 1, "hiddenRoots": ["Secret"]])
        }
        let api = StubURLProtocol.api()
        for (title, ask) in questions {
            for goesWithItsRows in [false, true] {
                var isServerThere = false
                let visibility = VisibilityStore(apiProvider: { isServerThere ? api : nil },
                                                 cacheDir: dir.appendingPathComponent(UUID().uuidString))
                var revision = 0
                func hide(_ roots: [String]) {
                    revision += 1
                    visibility.testApply(owner: "o1", revision: revision, roots: roots)
                }
                hide([])
                let asked = Asked()
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: Rows(
                    asked: asked, store: offline, goesWithItsRows: goesWithItsRows)
                    .environmentObject(visibility))
                window.isHidden = false
                defer { window.isHidden = true }
                func isUp() -> Bool {
                    (window.rootViewController?.presentedViewController as? UIAlertController)?.title == title
                }
                func question(_ expected: Bool, _ when: String, line: UInt = #line) async {
                    let came = await eventually {
                        isUp() == expected && asked.isAny == expected
                            && (expected || window.rootViewController?.presentedViewController == nil)
                    }
                    XCTAssertTrue(came, "\(title) \(goesWithItsRows): \(when)", line: line)
                }

                await settle(0.1)
                ask(asked)
                await question(true, "asked")
                hide(["Other"])
                await settle(0.3)
                await question(true, "another work is hidden")
                hide(["Secret"])
                await question(false, "hidden")
                hide([])
                await settle(0.3)
                await question(false, "shown again")

                // Hidden all along in 全表示モード, which then ends.
                visibility.showAll = true
                hide(["Secret"])
                ask(asked)
                await question(true, "asked in 全表示モード")
                visibility.showAll = false
                await question(false, "全表示モード ended")
                guard !goesWithItsRows else { continue }

                // Another account signs in: nothing is known until its list
                // is there.
                hide([])
                ask(asked)
                await question(true, "asked again")
                visibility.accountChanged()
                XCTAssertEqual(visibility.guardPath("Secret"), .pending)
                await settle(0.3)
                await question(true, "not judged yet")
                isServerThere = true
                await visibility.refresh()
                await question(false, "judged")
            }
        }
    }

    /// The tree a library store starts from: `Other`, and `Secret` with two
    /// volumes.
    private func keepTree(host: String?) throws {
        struct Kept: Encodable {
            struct Snapshot: Encodable { var tree: [TreeNode]; var generation: Int }
            var snapshot: Snapshot
        }
        let pages = (0..<3).map { TreeNode(name: "p\($0).jpg", type: "image") }
        let tree = [TreeNode(name: "Other", type: "folder", children: pages),
                    TreeNode(name: "Secret", type: "folder", children: [
                        TreeNode(name: "1", type: "folder", children: pages),
                        TreeNode(name: "2", type: "folder", children: pages),
                    ])]
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let file = support.appendingPathComponent(LibraryStore.snapshotFileName(host: host))
        files.append(file)
        try JSONEncoder().encode(Kept(snapshot: .init(tree: tree, generation: 1))).write(to: file)
    }
}
