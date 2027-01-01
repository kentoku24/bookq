import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// What another device read reaches an open reader through `AppModel`. A
/// book that was hidden there, too, must not be named here.
@MainActor
final class ReaderNewsTests: XCTestCase {
    private static let host = "reader-news.test"
    private static let scope = "\(host)|anon"
    private static let owner = "reader-news-owner"
    private static let visibilityPath = "/api/v1/folder-visibility"
    private static let positionsPath = "/api/v1/reading-positions"

    private var model: AppModel!
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        StubURLProtocol.reset()
        forget()
        suiteName = "ReaderNewsTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        serve(hidden: [], otherReadAt: 1)

        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [StubURLProtocol.self]
        model = AppModel(network: network)
        model.config.serverURLString = "https://\(Self.host)"
        model.progress.nowMs = { 1000 }
        model.didLogin()
        // As with a reader on screen: nothing polls.
        model.setReaderPresented(true)
        await model.library?.load()
        XCTAssertEqual(model.library?.tree.map(\.name), ["Long", "Other"])
        let isKnown = await eventually { self.model.visibility.isCurrent }
        XCTAssertTrue(isKnown)
        model.online.reportSuccess()
    }

    override func tearDown() async throws {
        model.library?.stopPolling()
        model.progress.attach(nil)
        model = nil
        defaults.removePersistentDomain(forName: suiteName)
        forget()
        StubURLProtocol.reset()
    }

    /// What the app keeps on the device for this server.
    private func forget() {
        for key in ["serverURL", ReadingProgressStore.storageKey(scope: Self.scope)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for file in ["visibility/last-owner.txt", "visibility/\(Self.owner).json",
                     LibraryStore.snapshotFileName(host: Self.host)] {
            try? FileManager.default.removeItem(at: support.appendingPathComponent(file))
        }
    }

    private func book(_ name: String) -> [String: Any] {
        ["name": name, "type": "folder",
         "children": (1...3).map { ["name": "p\($0).png", "type": "image"] }]
    }

    /// The server from now on. `hidden` nil: it cannot say. `pictures` lie
    /// at the top of the library.
    private func serve(hidden: [String]?, otherReadAt ts: Int, nodes: [[String: Any]]? = nil,
                       pictures: [String] = []) {
        let books = nodes ?? [book("Long"), book("Other")]
        let answers = [
            "/api/v1/version": StubURLProtocol.json(["version": "1"]),
            "/api/v1/tree": StubURLProtocol.json(
                ["kind": "tree", "generation": 1,
                 "nodes": books + pictures.map { ["name": $0, "type": "image"] }]),
            // Asked about archives that hold no page.
            "/api/v1/works": StubURLProtocol.json(["works": [["id": "w", "title": "W", "books": [
                ["path": "S/B.zip", "label": "B", "kind": "volume", "pages": 0],
                ["path": "Other", "label": "Other", "kind": "volume", "pages": 0],
            ]]]]),
            Self.visibilityPath: hidden.map {
                StubURLProtocol.json(["owner": Self.owner, "revision": ts, "hiddenRoots": $0])
            } ?? StubURLProtocol.json([:], status: 500),
            Self.positionsPath: StubURLProtocol.json(
                ["positions": [["folder": "Other", "page": 1, "total": 3, "ts": ts]]]),
        ]
        let none = StubURLProtocol.json([:], status: 404)
        let listing = StubURLProtocol.json(["folder": "", "images": pictures])
        let slow = Self.visibilityPath
        StubURLProtocol.asyncHandler = { request in
            let path = request.url?.path ?? ""
            // Positions asked for at the same time would be here first.
            if path == slow { try? await Task.sleep(for: .milliseconds(100)) }
            if path == "/api/v1/images", !pictures.isEmpty, let url = request.url,
               let asked = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
               asked.contains(where: { $0.name == "folder" && $0.value?.isEmpty != false }) {
                return listing
            }
            return answers[path] ?? none
        }
    }

    /// The library with S (A, a broken B, C, a hidden D) and T (E, F).
    private func serveVolumes() async throws {
        func folder(_ name: String, _ children: [[String: Any]]) -> [String: Any] {
            ["name": name, "type": "folder", "children": children]
        }
        let broken: [String: Any] = ["name": "B.zip", "type": "folder", "archive": true,
                                     "children": [Any]()]
        serve(hidden: ["S/D"], otherReadAt: 1, nodes: [
            folder("S", [book("A"), broken, book("C"), book("D")]), folder("T", [book("E"), book("F")]),
        ])
        let library = try XCTUnwrap(model.library)
        await library.load(force: true)
        await library.brokenCheck.running?.value
        XCTAssertTrue(library.isBroken("S/B.zip"))
        await model.visibility.refresh(afterChange: true)
        XCTAssertTrue(model.visibility.isHidden("S/D"))
    }

    /// What `openReader` asks for, as `ReaderScreen` opens it.
    private func presented() async throws -> ReaderSession {
        guard case .solo(let path, let fromStart)? = model.openReader else {
            throw URLError(.resourceUnavailable)
        }
        let session = ReaderSession(path: path, deps: .init(model: model),
                                    prefs: ReaderPreferences(defaults: defaults),
                                    startFromBeginning: fromStart,
                                    hop: model.takeReaderHop(to: path))
        await session.load(viewport: CGSize(width: 390, height: 844))
        XCTAssertEqual(session.loadState, .ready)
        return session
    }

    /// `Long` in the reader, as `ReaderScreen` opens it.
    private func reading() async throws -> ReaderSession {
        let session = ReaderSession(path: "Long", deps: .init(model: model),
                                    prefs: ReaderPreferences(defaults: defaults))
        await session.load(viewport: CGSize(width: 390, height: 844))
        XCTAssertEqual(session.loadState, .ready)
        return session
    }

    /// The app comes back in one of its ways while `Long` is open and
    /// another device has gone on to `Other`.
    private func check(_ comeBack: () -> Void, _ message: String) async throws {
        // Without an answer the list of the round before is still in hand,
        // and it does not have `Other`.
        let rounds: [(hidden: [String]?, isNamed: Bool)] = [([], true), (nil, false), (["Other"], false)]
        for (n, round) in rounds.enumerated() {
            let what = "\(message), hidden: \(round.hidden?.description ?? "unknown")"
            let ts = 2000 + n * 1000
            let session = try await reading()
            XCTAssertNil(session.elsewhere, what)
            serve(hidden: round.hidden, otherReadAt: ts)
            StubURLProtocol.requests = []
            comeBack()
            let arrived = await eventually { self.model.progress.entries["Other"]?.ts == ts }
            XCTAssertTrue(arrived, what)
            XCTAssertEqual(session.elsewhere?.text,
                           round.isNamed ? "別の端末の続き: Other 2ページへ" : nil, what)
            let asked = StubURLProtocol.requests.filter { $0.request.httpMethod == "GET" }
                .compactMap { $0.request.url?.path }
            let hiddenList = try XCTUnwrap(asked.firstIndex(of: Self.visibilityPath), what)
            let positions = try XCTUnwrap(asked.firstIndex(of: Self.positionsPath), what)
            XCTAssertLessThan(hiddenList, positions, what)
            session.close()
        }
    }

    func testABookHiddenElsewhereIsNotNamedInTheForeground() async throws {
        try await check({ model.foregrounded() }, "foreground")
    }

    func testABookHiddenElsewhereIsNotNamedOnceOnlineAgain() async throws {
        try await check({ model.onlineRecovered() }, "online again")
    }

    /// The 札 leads to another volume, then to another book: the reader goes
    /// on in the volumes around that place, past the broken B, and nothing
    /// tells that S has a hidden D.
    func testWhereTheOfferLeadsTheReadingGoesOn() async throws {
        try await serveVolumes()
        model.openReader = .solo(path: "S/A", fromStart: false)
        func volumes(_ s: ReaderSession) -> [String]? { s.work?.chapters.map(\.name) }

        let s = try await presented()
        XCTAssertEqual(volumes(s), ["A", "C"])
        s.turn(.next)
        model.progress.mergeRemote(path: "S/C", page: 1, total: 3, ts: 5000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: C 2ページへ")
        s.followElsewhere()
        XCTAssertEqual(s.chapterTitle, "C")
        XCTAssertEqual(s.counterText, "2 / 3")
        XCTAssertEqual(s.chapterBanner, "C", "gone to, not turned to")
        s.turn(.previous)
        s.turn(.previous)
        XCTAssertEqual(s.chapterBanner, "A（B.zipは開けません）")
        for _ in 0..<4 { s.turn(.next) }
        XCTAssertEqual(s.ending?.lines, ["Cまで読みました", "続きが届いたら、棚のこの作品に並びます",
                                         "もう一度めくると棚に戻ります"])

        model.progress.mergeRemote(path: "T/F", page: 0, total: 3, ts: 9000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: T F 1ページへ")
        s.followElsewhere()
        XCTAssertEqual(model.openReader, .solo(path: "T/F", fromStart: false))
        let other = try await presented()
        XCTAssertEqual(volumes(other), ["E", "F"])
        XCTAssertEqual(other.chapterTitle, "F")
        XCTAssertEqual(other.wayBack?.text, "S C 3ページへ戻る")
        for _ in 0..<3 { other.turn(.next) }
        XCTAssertEqual(other.ending?.title, "Fまで読みました")
        other.close()
    }

    /// The pictures at the top of the library have the empty path, which no
    /// node of the tree has. They are led away from and back to like any book.
    func testThePicturesAtTheTopAreLedBackTo() async throws {
        serve(hidden: [], otherReadAt: 1, pictures: ["a.png", "b.png", "c.png"])
        let library = try XCTUnwrap(model.library)
        await library.load(force: true)
        model.openReader = .solo(path: "", fromStart: false)
        let s = try await presented()
        XCTAssertEqual(s.counterText, "1 / 3")
        s.turn(.next)
        // In the same book, too, the offers say where they lead.
        model.progress.mergeRemote(path: "", page: 2, total: 3, ts: 4000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: このフォルダを読む 3ページへ")
        s.followElsewhere()
        XCTAssertEqual(s.wayBack?.text, "このフォルダを読む 2ページへ戻る")
        s.goBack()
        XCTAssertEqual(s.counterText, "2 / 3")

        model.progress.mergeRemote(path: "Other", page: 1, total: 3, ts: 5000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Other 2ページへ")
        s.followElsewhere()
        XCTAssertEqual(model.openReader, .solo(path: "Other", fromStart: false))
        let other = try await presented()
        XCTAssertEqual(other.wayBack?.text, "このフォルダを読む 2ページへ戻る")
        other.recheckOffers()
        XCTAssertNotNil(other.wayBack)

        // Read on elsewhere meanwhile: back is still the page left here.
        model.progress.mergeRemote(path: "", page: 0, total: 3, ts: 6000)
        other.goBack()
        XCTAssertEqual(model.openReader, .solo(path: "", fromStart: false))
        let back = try await presented()
        XCTAssertEqual(back.counterText, "2 / 3")
        XCTAssertNil(back.wayBack)
        back.close()
        XCTAssertEqual(model.progress.entries[""]?.page, 1)
        XCTAssertGreaterThan(try XCTUnwrap(model.progress.entries[""]?.ts), 6000)
    }

    /// The session ends in a later volume than the one that was opened. The
    /// same person signs in again and is where the reading was.
    func testAnExpiredSessionComesBackToTheVolumeBeingRead() async throws {
        try await serveVolumes()
        model.openReader = .solo(path: "S/A", fromStart: true)
        let s = try await presented()
        for _ in 0..<4 { s.turn(.next) }
        XCTAssertEqual(s.chapterTitle, "C")
        XCTAssertEqual(s.counterText, "2 / 3")
        XCTAssertEqual(model.openReader, .solo(path: "S/A", fromStart: true),
                       "another one would be another reader")

        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .login)
        s.close()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.openReader, .solo(path: "S/C", fromStart: false))
        let again = try await presented()
        XCTAssertEqual(again.chapterTitle, "C")
        XCTAssertEqual(again.counterText, "2 / 3")
        again.turn(.next)
        again.close()
        XCTAssertEqual(model.progress.entries["S/C"]?.page, 2)
        XCTAssertEqual(model.progress.entries["S/A"]?.page, 2)

        // The next book is another matter.
        model.closeSoloReader()
        model.openReader = .solo(path: "T/E", fromStart: false)
        model.sessionDidExpire()
        XCTAssertEqual(model.openReader, .solo(path: "T/E", fromStart: false))
    }

    /// The hidden list could not be had when the news came: it is named, or
    /// not, once the list is there.
    func testABookIsNamedOnceTheHiddenListIsKnown() async throws {
        for (n, (hidden, isNamed)) in [([], true), (["Other"], false)].enumerated() {
            let ts = 2000 + n * 1000
            let session = try await reading()
            serve(hidden: nil, otherReadAt: ts)
            model.foregrounded()
            let arrived = await eventually { self.model.progress.entries["Other"]?.ts == ts }
            XCTAssertTrue(arrived)
            XCTAssertNil(session.elsewhere)
            serve(hidden: hidden, otherReadAt: ts)
            StubURLProtocol.requests = []
            model.foregrounded()
            let isKnown = await eventually { self.model.visibility.isCurrent }
            XCTAssertTrue(isKnown)
            // As the reader's view does (`ReaderOfferChecks`).
            session.recheckOffers()
            XCTAssertEqual(session.elsewhere?.text,
                           isNamed ? "別の端末の続き: Other 2ページへ" : nil, "\(hidden)")
            // The positions are asked for after the list. The next round's
            // must not come as the answer to that, while the list is known.
            let isAsked = await eventually {
                StubURLProtocol.requests.contains { $0.request.url?.path == Self.positionsPath }
            }
            XCTAssertTrue(isAsked)
            await model.progress.syncWithServer()   // joins the one that asked
            session.close()
        }
    }

    /// The file of the book that is offered turns out to be damaged. The tree
    /// alone does not tell: that comes a request later.
    func testAnOfferGoesWhenItsBookIsFoundDamaged() async throws {
        let session = try await reading()
        serve(hidden: [], otherReadAt: 2000)
        model.foregrounded()
        let isOffered = await eventually { session.elsewhere != nil }
        XCTAssertTrue(isOffered)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        window.rootViewController = UIHostingController(rootView: Color.clear
            .modifier(ReaderOfferChecks(session: session, library: model.library))
            .environmentObject(model.visibility).environmentObject(model.online)
            .environment(model.offline))
        window.makeKeyAndVisible()
        await settle()
        XCTAssertNotNil(session.elsewhere)

        serve(hidden: [], otherReadAt: 2000, nodes: [
            book("Long"), ["name": "Other", "type": "folder", "archive": true, "children": [Any]()],
        ])
        let library = try XCTUnwrap(model.library)
        await library.load(force: true, refreshVisibility: false)
        let isGone = await eventually { session.elsewhere == nil }
        XCTAssertTrue(library.isBroken("Other"))
        XCTAssertTrue(isGone)
        session.close()
    }

    /// The app may start with a book open (`bookToResume`).
    func testABookHiddenElsewhereIsNotNamedAfterTheLaunch() async throws {
        try await check({ Task { await model.boot() } }, "launch")
    }
}
