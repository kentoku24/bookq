import BookqCore
import os
import XCTest
@testable import Bookq

/// A volume whose file is damaged on the server while the device has pages of
/// it: downloaded by the user, or kept by the app itself.
@MainActor
final class DamagedVolumeCopyTests: XCTestCase {
    private static let volumes = ["S/第1巻.zip", "S/第2巻.zip", "S/第3巻.zip"]
    private static let volume = volumes[1]
    private static let pages = StubLibrary.names(3)
    private static let notice = "ファイルが壊れていて開けません"

    private var model: AppModel!
    private var library: LibraryStore!
    private var host = ""
    private var folder: URL!

    /// The app on a server where the second of three volumes is damaged. It
    /// was read up to its second page.
    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
        host = "damaged-\(UUID().uuidString.lowercased()).test"
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(host, isDirectory: true)
        let stub = StubLibrary.shelf(Self.volumes, broken: [Self.volume])
        let visibility = StubURLProtocol.json(["owner": "o", "revision": 1, "hiddenRoots": [String]()])
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/v1/tree", "/api/v1/images", "/api/v1/works", "/api/v1/book":
                stub.answer(request)
            case "/api/v1/folder-visibility": visibility
            default: .init(status: 404, body: Data())
            }
        }
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [StubURLProtocol.self]
        model = AppModel(network: network, visibilityCache: folder)
        model.config.serverURLString = "https://\(host)"
        model.didLogin()
        // As with a reader on screen: nothing polls.
        model.setReaderPresented(true)
        library = try XCTUnwrap(model.library)
        model.progress.mergeRemote(path: Self.volume, page: 1, total: 3, ts: 1000)
        await library.load()
        let isKnown = await eventually {
            self.model.visibility.isCurrent && self.library.isDamaged(Self.volume)
        }
        XCTAssertTrue(isKnown)
        model.online.reportSuccess()
    }

    override func tearDown() async throws {
        library.stopPolling()
        model.progress.attach(nil)
        try? FileManager.default.removeItem(at: model.offline.directory)
        try? FileManager.default.removeItem(at: folder)
        LibraryStore.removeSnapshot(host: host)
        for key in ["serverURL", ReadingProgressStore.storageKey(scope: model.progress.lastScope)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        library = nil
        model = nil
        StubURLProtocol.reset()
    }

    /// The first `count` pages are on the device, and no others.
    private func save(_ count: Int, automatic: Bool) throws {
        let offline = model.offline, directory = offline.dirURL(for: Self.volume)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in Self.pages.prefix(count) {
            try Data([0xFF]).write(to: offline.fileURL(folder: Self.volume, name: name))
        }
        offline.testPut(.init(folder: Self.volume, pageCount: 3, cachedCount: count,
                              bytes: Int64(count), thumb: Self.pages[0], names: Self.pages,
                              addedAt: 1, lastReadAt: 1, automatic: automatic ? true : nil))
    }

    /// The last line of its card on the shelf.
    private var card: String? {
        ContinueShelf.items(progress: model.progress, library: library,
                            visibility: model.visibility, isOnline: true)
            .first { ServerPath.same($0.path, Self.volume) }
            .map { ContinueShelf.detail($0.entry, isBroken: library.isBroken($0.path)) }
    }

    private var tile: BrowseGridItem? {
        let tiles = library.levelItems(path: "S", sort: .title)
        XCTAssertEqual(tiles.map(\.path), Self.volumes)
        return tiles.first { ServerPath.same($0.path, Self.volume) }
    }

    /// The reader `openReader` asks for, as `ReaderScreen` opens it.
    private func presented(line: UInt = #line) async throws -> ReaderSession {
        guard case .solo(let path, let fromStart)? = model.openReader else {
            throw URLError(.resourceUnavailable)
        }
        XCTAssertEqual(path, Self.volume, line: line)
        let suite = "damaged-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let session = ReaderSession(
            path: path, deps: .init(model: model),
            prefs: ReaderPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))),
            startFromBeginning: fromStart, hop: model.takeReaderHop(to: path))
        await session.load(viewport: CGSize(width: 390, height: 844))
        XCTAssertEqual(session.loadState, .ready, line: line)
        return session
    }

    func testOnlyACopyThatIsABookIsRead() async throws {
        // `counter`: what the opened reader shows; nil when it does not open.
        let copies: [(saved: Int, automatic: Bool, counter: String?)] = [
            (1, true, nil), (2, true, nil), (3, true, "2 / 3"), (3, false, "2 / 3"),
            (1, false, "1 / 1"),
        ]
        for (saved, automatic, counter) in copies {
            let what = "\(saved) of 3, automatic: \(automatic)"
            try save(saved, automatic: automatic)
            XCTAssertEqual(card, counter == nil ? Self.notice : "p.2 / 3", what)
            let tile = try XCTUnwrap(tile, what)
            XCTAssertEqual(tile.isBroken, counter == nil, what)
            XCTAssertTrue(library.opensReader(tile.path, tile.node), what)

            model.openWork(Self.volume)
            guard let counter else {
                XCTAssertNil(model.openReader, what)
                XCTAssertEqual(model.notice, Self.notice, what)
                continue
            }
            let session = try await presented()
            XCTAssertEqual(session.counterText, counter, what)
            session.close()
            model.closeSoloReader()
        }
    }

    /// A folder or an archive without pages, here or there, has a level.
    func testAnEmptyFolderStillOpensItsLevel() throws {
        let empty = TreeNode(name: "e", type: "folder", children: [])
        let archive = TreeNode(name: "e.zip", type: "folder", children: [], archive: true)
        XCTAssertFalse(library.opensReader("S/e", empty))
        XCTAssertFalse(library.opensReader("S/e.zip", archive))
        try save(3, automatic: false)
        XCTAssertFalse(library.opensReader(Self.volume, empty), "no archive")
        XCTAssertTrue(library.opensReader(Self.volume, archive))
    }

    /// Pages come and go without the server being asked again, and what is on
    /// screen is told.
    func testTheShelfFollowsTheCopy() async throws {
        let model = try XCTUnwrap(model), library = try XCTUnwrap(library)
        // Asked about while all of its pages are here.
        try save(3, automatic: true)
        await library.load(force: true)
        await library.brokenCheck.running?.value
        XCTAssertEqual(card, "p.2 / 3")
        let asked = StubURLProtocol.hits(path: "api/v1/works")

        /// Whether a view that shows the card, and one that shows the tile,
        /// is drawn again after `change`.
        func redraws(_ change: () -> Void) -> [Bool] {
            let told = OSAllocatedUnfairLock(initialState: [false, false])
            withObservationTracking { _ = card } onChange: { told.withLock { $0[0] = true } }
            withObservationTracking { _ = tile } onChange: { told.withLock { $0[1] = true } }
            change()
            return told.withLock { $0 }
        }
        XCTAssertEqual(redraws { model.offline.removeAutomatic([Self.volume]) }, [true, true])
        XCTAssertEqual(card, Self.notice)
        XCTAssertEqual(tile?.isBroken, true)

        let kept = OfflineVolume(leaf: Self.volume, names: Self.pages, isAutomatic: true)
        model.offline.putPages(of: kept, count: 2, bytes: 2)
        XCTAssertEqual(card, Self.notice)
        XCTAssertEqual(redraws { model.offline.putPages(of: kept, count: 3, bytes: 3) },
                       [true, true])
        XCTAssertEqual(card, "p.2 / 3")
        XCTAssertEqual(tile?.isBroken, false)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), asked)
    }

    /// The reader leads to another book only when that can be read.
    func testAnOpenReaderStaysWhenTheOtherBookIsDamaged() async throws {
        model.openWork(Self.volumes[0])
        let reader = try XCTUnwrap(model.openReader)
        let hop = ReaderHop(path: Self.volume, page: 2)
        for saved in 0...2 {
            if saved > 0 { try save(saved, automatic: true) }
            XCTAssertFalse(model.openBook(hop), "\(saved) of 3")
            XCTAssertEqual(model.openReader, reader, "\(saved) of 3")
        }
        try save(3, automatic: true)
        XCTAssertTrue(model.openBook(hop))
        let session = try await presented()
        XCTAssertEqual(session.counterText, "3 / 3")
        session.close()
    }
}
