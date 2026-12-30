import BookqCore
import UIKit
import XCTest
@testable import Bookq

/// Bookmarks as the reader puts and removes them: by what is on screen.
@MainActor
final class BookmarkTests: XCTestCase {
    nonisolated private static let scope = "bookmarks.test|anon"
    private static let portrait = CGSize(width: 390, height: 844)
    private static let landscape = CGSize(width: 844, height: 390)

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var root: URL!
    private var progress: ReadingProgressStore!
    private var notes: ReaderNotesStore!

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "BookmarkTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        removeKept()
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        notes = ReaderNotesStore(scopeProvider: { Self.scope })
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        removeKept()
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    private func removeKept() {
        for key in [ReadingProgressStore.storageKey(scope: Self.scope),
                    ReaderNotesStore.storageKey(scope: Self.scope)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static let nfc = "\u{304C}", nfd = "\u{304B}\u{3099}"

    private static func book(_ name: String, pages: Int) -> TreeNode {
        TreeNode(name: name, type: "folder", children: (0..<pages).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })
    }

    private func opened(_ path: String, viewport: CGSize = BookmarkTests.landscape,
                        notes: ReaderNotesStore? = nil) async -> ReaderSession {
        let session = ReaderSession(
            path: path,
            deps: .init(api: StubURLProtocol.api(),
                        tree: [Self.book("Other", pages: 4), Self.book(Self.nfc, pages: 1),
                               Self.book(Self.nfd, pages: 1)],
                        progress: progress,
                        offline: OfflineStore(apiProvider: { nil },
                                              root: root.appendingPathComponent("offline")),
                        originalImages: false,
                        pipeline: ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                                memoryLimitBytes: 1024 * 1024, aspectRatioFile: nil),
                        notes: notes ?? self.notes),
            prefs: ReaderPreferences(defaults: defaults))
        await session.load(viewport: viewport)
        XCTAssertEqual(session.loadState, .ready)
        return session
    }

    private func key(_ page: String) -> String { "mark/Other/\(page).jpg" }

    /// Keys of the bookmarks that are there, not of the removed ones.
    private var marked: [String] {
        notes.notes.filter { $0.value.value != nil }.map(\.key).sorted()
    }

    // MARK: - By what is on screen

    func testMarksTheFirstPageOfTheSpread() async {
        let session = await opened("Other")
        session.goTo(page: 3, animated: false)
        XCTAssertEqual(session.work?.spreads[session.currentSpread], [2, 3])
        XCTAssertFalse(session.isSpreadBookmarked)
        session.toggleBookmark()
        XCTAssertTrue(session.isSpreadBookmarked)
        XCTAssertEqual(notes.notes.map(\.key), ["mark/Other/p02.jpg"])
        XCTAssertEqual(notes.notes["mark/Other/p02.jpg"]?.value, .object([:]))
        session.goTo(page: 0, animated: false)
        XCTAssertFalse(session.isSpreadBookmarked)
        session.close()
    }

    func testRemovingClearsTheWholeSpread() async {
        for pages in [["p03"], ["p02", "p03"]] {
            notes.set(pages.map { (key($0), .object([:])) })
            let session = await opened("Other")
            session.goTo(page: 2, animated: false)
            XCTAssertTrue(session.isSpreadBookmarked, "\(pages)")
            session.toggleBookmark()
            XCTAssertFalse(session.isSpreadBookmarked, "\(pages)")
            XCTAssertEqual(marked, [], "\(pages)")
            session.close()
        }
    }

    /// A page on its own is all there is upright.
    func testUprightOnlyThePageOnScreenCounts() async {
        notes.set([(key("p03"), .object([:]))])
        let session = await opened("Other", viewport: Self.portrait)
        session.goTo(page: 2, animated: false)
        XCTAssertFalse(session.isSpreadBookmarked)
        session.toggleBookmark()
        XCTAssertEqual(marked, [key("p02"), key("p03")])
        session.close()
    }

    /// The face after the last page covers it, and is no page itself.
    func testTheEndFaceTakesNoBookmark() async {
        notes.set([(key("p03"), .object([:]))])
        let session = await opened("Other", viewport: Self.portrait)
        session.goTo(page: 3, animated: false)
        XCTAssertTrue(session.isSpreadBookmarked)
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        XCTAssertFalse(session.isSpreadBookmarked)
        session.toggleBookmark()
        XCTAssertEqual(marked, [key("p03")])
        session.turn(.previous)
        XCTAssertTrue(session.isSpreadBookmarked)
        session.close()
    }

    func testBookmarkingDoesNotTouchTheReadingPosition() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 1000)
        let sync = ProgressSync(api: StubURLProtocol.api())
        sync.sleep = { _ in }
        progress.attach(sync)
        let session = await opened("Other")
        XCTAssertEqual(session.currentIdx, 2)
        session.toggleBookmark()
        session.toggleBookmark()
        XCTAssertEqual(notes.notes.count, 1)
        try await Task.sleep(for: ReaderSession.saveDelay + .milliseconds(200))
        session.close()
        await settle()
        XCTAssertEqual(progress.entries["Other"]?.page, 2)
        XCTAssertEqual(progress.entries["Other"]?.ts, 1000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 0)
        sync.reset()
    }

    /// A reader still leaving the screen after the account changed.
    func testAReaderOfThePreviousAccountWritesNothing() async {
        var scope = Self.scope
        let store = ReaderNotesStore(scopeProvider: { scope })
        store.set([(key("p00"), .object([:]))])
        let session = await opened("Other", notes: store)
        XCTAssertTrue(session.isSpreadBookmarked)
        scope = "bookmarks.test|bob"
        store.scopeChanged()
        XCTAssertFalse(session.isSpreadBookmarked)
        XCTAssertEqual(session.bookmarkedPages, [])
        session.toggleBookmark()
        XCTAssertEqual(store.notes.count, 0)
        session.close()
    }

    // MARK: - Kept on the device

    func testNormalizationVariantsAreDifferentPages() async {
        for folder in [Self.nfc, Self.nfd] {
            let session = await opened(folder)
            XCTAssertFalse(session.isSpreadBookmarked)
            session.toggleBookmark()
            session.close()
        }
        notes = ReaderNotesStore(scopeProvider: { Self.scope })
        XCTAssertEqual(notes.pages(with: .bookmark),
                       [Self.nfc + "/p00.jpg", Self.nfd + "/p00.jpg"])
        XCTAssertEqual(notes.notes.count, 2)

        let session = await opened(Self.nfc)
        session.toggleBookmark()
        session.close()
        notes = ReaderNotesStore(scopeProvider: { Self.scope })
        XCTAssertEqual(notes.pages(with: .bookmark), [Self.nfd + "/p00.jpg"])
    }

    func testMarksSurviveANewStore() async {
        StubURLProtocol.failWith = .notConnectedToInternet
        notes.attach(ReaderStateSync(api: StubURLProtocol.api()))
        notes.set([(key("p01"), .object([:]))])
        notes.set([(key("p02"), .object([:]))])
        notes.set([(key("p01"), nil)])
        await notes.syncWithServer()

        notes = ReaderNotesStore(scopeProvider: { Self.scope })
        XCTAssertEqual(notes.pages(with: .bookmark), ["Other/p02.jpg"])
        XCTAssertEqual(notes.notes.count, 2)
        XCTAssertEqual(notes.notes[key("p01")]?.value, nil)
        XCTAssertEqual(notes.notes[key("p01")]?.isSent, false)
    }
}
