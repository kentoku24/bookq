import BookqCore
import os
import UIKit
import XCTest
@testable import Bookq

/// A volume whose file is damaged on the server while the device has pages of
/// it: downloaded by the user, or kept by the app itself. Every page together
/// is the volume; fewer are none, or their count would be saved as its length.
@MainActor
final class DamagedVolumeCopyTests: XCTestCase {
    private static let volumes = ["S/第1巻.zip", "S/第2巻.zip", "S/第3巻.zip"]
    private static let volume = volumes[1]
    private static let pages = StubLibrary.names(20)
    private static let notice = "ファイルが壊れていて開けません"
    private static let positions = "/api/v1/reading-positions"

    private var model: AppModel!
    private var library: LibraryStore!
    private var host = ""
    private var folder: URL!

    /// The app on a server where the second of three volumes is damaged. It
    /// was read up to its 16th page.
    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
        host = "damaged-\(UUID().uuidString.lowercased()).test"
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(host, isDirectory: true)
        serve()
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [StubURLProtocol.self]
        model = AppModel(network: network, visibilityCache: folder)
        model.config.serverURLString = "https://\(host)"
        model.didLogin()
        // As with a reader on screen: nothing polls.
        model.setReaderPresented(true)
        library = try XCTUnwrap(model.library)
        model.progress.mergeRemote(path: Self.volume, page: 15, total: 20, ts: 1000)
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

    /// `book`: what `/api/v1/book` says of the damaged volume.
    private func serve(book: Int = 404) {
        var stub = StubLibrary.shelf(Self.volumes, broken: [Self.volume])
        stub.book[Self.volume] = book
        let library = stub
        let visibility = StubURLProtocol.json(["owner": "o", "revision": 1, "hiddenRoots": [String]()])
        let positions = StubURLProtocol.json(["positions": [Any]()])
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/v1/tree", "/api/v1/images", "/api/v1/works", "/api/v1/book":
                library.answer(request)
            case "/api/v1/folder-visibility": visibility
            case Self.positions: positions
            default: .init(status: 404, body: Data())
            }
        }
    }

    private func ask() async {
        await library.load(force: true)
        await library.brokenCheck.running?.value
    }

    /// The first `count` pages are on the device, and no others.
    private func save(_ count: Int, automatic: Bool) throws {
        let offline = model.offline, directory = offline.dirURL(for: Self.volume)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in Self.pages.prefix(count) {
            try Data([0xFF]).write(to: offline.fileURL(folder: Self.volume, name: name))
        }
        offline.testPut(.init(folder: Self.volume, pageCount: 20, cachedCount: count,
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

    /// Its tile in the level of the series and among the search results.
    private var tiles: [BrowseGridItem] {
        (library.levelItems(path: "S", sort: .title)
            + SearchResultsView.localItems(library.folderMatches("第2巻"), besides: [], in: library))
            .filter { ServerPath.same($0.path, Self.volume) }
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
        return session
    }

    /// Pages on the device, and whether the app put them there by itself.
    private static let parts = [(4, false), (19, false), (4, true), (19, true)]

    func testOnlyEveryPageTogetherIsAVolume() async throws {
        for (count, automatic) in Self.parts + [(20, true), (20, false)] {
            let what = "\(count) of 20, automatic: \(automatic)", isWhole = count == 20
            try save(count, automatic: automatic)
            XCTAssertEqual(card, isWhole ? "p.16 / 20" : Self.notice, what)
            XCTAssertEqual(tiles.map(\.isBroken), [!isWhole, !isWhole], what)
            // A tap on a tile opens the reader, or its level.
            XCTAssertEqual(tiles.map { BrowseModel.drillsDown($0.node) }, [!isWhole, !isWhole], what)

            model.openWork(Self.volume)
            guard isWhole else {
                XCTAssertNil(model.openReader, what)
                XCTAssertEqual(model.notice, Self.notice, what)
                continue
            }
            let session = try await presented()
            XCTAssertEqual(session.loadState, .ready, what)
            XCTAssertEqual(session.counterText, "16 / 20", what)
            session.close()
            model.closeSoloReader()
        }
    }

    /// The server has not said yet that the file is damaged.
    func testPartOfAVolumeNeverReplacesThePositionInIt() async throws {
        func sent() -> [Int?] {
            StubURLProtocol.requests.filter {
                $0.request.httpMethod == "PUT" && $0.request.url?.path == Self.positions
            }.map { StubURLProtocol.decodedBody($0)?["total"] as? Int }
        }
        /// Opens it, turns a page and closes it.
        func read() async throws -> ReaderSession.LoadState {
            model.openWork(Self.volume)
            let session = try await presented()
            let state = session.loadState
            session.turn(.next)
            session.close()
            model.closeSoloReader()
            await model.progress.syncWithServer()
            await settle()
            return state
        }
        serve(book: 503)
        await ask()
        XCTAssertFalse(library.isDamaged(Self.volume))
        for (count, automatic) in Self.parts {
            let what = "\(count) of 20, automatic: \(automatic)"
            try save(count, automatic: automatic)
            let state = try await read()
            XCTAssertEqual(state, .empty, what)
            XCTAssertEqual(model.progress.entries[Self.volume]?.page, 15, what)
            XCTAssertEqual(model.progress.entries[Self.volume]?.total, 20, what)
            XCTAssertEqual(sent(), [], what)
        }

        try save(20, automatic: false)
        let state = try await read()
        XCTAssertEqual(state, .ready)
        XCTAssertEqual(model.progress.entries[Self.volume]?.page, 16)
        XCTAssertEqual(model.progress.entries[Self.volume]?.total, 20)
        XCTAssertEqual(sent(), [20])
    }

    /// The same few pages can be read without the server, in their places.
    func testOfflineSomePagesAreEnough() async throws {
        let found = library.folderMatches("第2巻")
        XCTAssertEqual(found.count, 1)
        StubURLProtocol.failWith = .notConnectedToInternet
        model.online.reportFail()
        XCTAssertFalse(model.online.isOnline)
        for (count, automatic) in Self.parts {
            let what = "\(count) of 20, automatic: \(automatic)"
            try save(count, automatic: automatic)
            XCTAssertEqual(card, "p.16 / 20", what)
            XCTAssertEqual(tiles.map(\.isBroken), [false, false], what)
            // Also in the results of a search from before.
            let results = SearchResultsView.localItems(found, besides: [], in: library)
            XCTAssertEqual(results.map(\.isBroken), [false], what)
            XCTAssertEqual(results.map { BrowseModel.drillsDown($0.node) }, [false], what)
            model.openWork(Self.volume)
            let session = try await presented()
            XCTAssertEqual(session.counterText, "16 / 20", what)
            session.close()
            model.closeSoloReader()
        }
        XCTAssertFalse(model.online.isOnline)
    }

    /// Its card and its tile show the first page, from the device: the server
    /// has no picture of it any more.
    func testAWholeCopyKeepsItsCover() async throws {
        try save(20, automatic: true)
        try UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).pngData {
            UIColor.blue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }.write(to: model.offline.fileURL(folder: Self.volume, name: Self.pages[0]))
        let node = try XCTUnwrap(library.node(at: Self.volume)), size = CGSize(width: 40, height: 60)
        for url in [
            ContinueShelf.coverURL(Self.volume, node: node, api: model.api, widthClass: .compact,
                                   scale: 2),
            BrowseCover.folderURL(path: Self.volume, node: node, api: model.api, thumbWidth: 400),
        ] {
            let url = try XCTUnwrap(url)
            XCTAssertEqual(url.path, "/thumb/\(Self.volume)/\(Self.pages[0])")
            let request = try XCTUnwrap(BrowseCover.request(url: url, coverSize: size, scale: 1))
            _ = try await ImagePipeline.shared.image(request)
        }
        XCTAssertFalse(StubURLProtocol.requests.contains {
            $0.request.url?.path.hasPrefix("/thumb/") == true
        })
    }

    /// Between its neighbours, in the header of the series, and as the volume
    /// that is kept next.
    func testAWholeCopyIsReadInItsPlace() async throws {
        let first = Self.volumes[0], last = Self.volumes[2]
        func order() -> ReadingOrder { library.readingOrder(for: first) }
        func next() -> SeriesHeader.Primary? {
            SeriesHeader.primary(works: library.volumes(of: "S"), leaves: [], entry: {
                ServerPath.same($0, first)
                    ? .init(page: 1, total: 2, ts: 1, title: nil, lastVisible: nil) : nil
            })
        }
        func kept() -> [String] {
            AutoKeepPlan.targets(cards: [.init(leaf: first)], order: { library.readingOrder(for: $0) })
        }
        for automatic in [false, true] {
            try save(19, automatic: automatic)
            XCTAssertEqual(order().chapters.map(\.fullPath), [first, last])
            XCTAssertEqual(order().skipped(between: first, and: last), ["第2巻.zip"])
            XCTAssertEqual(library.volumes(of: "S"), [first, last])
            XCTAssertEqual(next(), .next(path: last))
            XCTAssertEqual(kept(), [first, last])

            try save(20, automatic: automatic)
            XCTAssertEqual(order().chapters.map(\.fullPath), Self.volumes)
            XCTAssertEqual(order().skipped(between: first, and: last), [])
            XCTAssertEqual(library.volumes(of: "S"), Self.volumes)
            XCTAssertEqual(next(), .next(path: Self.volume))
            XCTAssertEqual(kept(), [first, Self.volume])
        }

        // And on from it.
        model.openWork(Self.volume)
        let session = try await presented()
        XCTAssertEqual(session.work?.chapters.map(\.fullPath), Self.volumes)
        session.goToNextChapter()
        XCTAssertEqual(session.counterText, "1 / 2")
        session.close()
    }

    /// Pages come and go without the server being asked again, and what is on
    /// screen is told.
    func testTheShelfFollowsTheCopy() async throws {
        let model = try XCTUnwrap(model), library = try XCTUnwrap(library)
        // Asked about while all of its pages are here.
        try save(20, automatic: true)
        await ask()
        XCTAssertEqual(card, "p.16 / 20")
        let asked = StubURLProtocol.hits(path: "api/v1/works")

        /// Whether a view that shows the card, the tile or the count of the
        /// volumes is drawn again after `change`.
        func redraws(_ change: () -> Void) -> [Bool] {
            let told = OSAllocatedUnfairLock(initialState: [false, false, false])
            withObservationTracking { _ = card } onChange: { told.withLock { $0[0] = true } }
            withObservationTracking { _ = tiles } onChange: { told.withLock { $0[1] = true } }
            withObservationTracking { _ = library.volumes(of: "S") } onChange: {
                told.withLock { $0[2] = true }
            }
            change()
            return told.withLock { $0 }
        }
        XCTAssertEqual(redraws { model.offline.removeAutomatic([Self.volume]) }, [true, true, true])
        XCTAssertEqual(card, Self.notice)
        XCTAssertEqual(tiles.map(\.isBroken), [true, true])
        XCTAssertEqual(library.volumes(of: "S").count, 2)

        let kept = OfflineVolume(leaf: Self.volume, names: Self.pages, isAutomatic: true)
        model.offline.putPages(of: kept, count: 19, bytes: 19)
        XCTAssertEqual(card, Self.notice)
        XCTAssertEqual(redraws { model.offline.putPages(of: kept, count: 20, bytes: 20) },
                       [true, true, true])
        XCTAssertEqual(card, "p.16 / 20")
        XCTAssertEqual(tiles.map(\.isBroken), [false, false])
        XCTAssertEqual(library.volumes(of: "S").count, 3)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), asked)

        // Pages of other volumes are none of its business.
        let builds = library.browseBuilds
        let other = OfflineVolume(leaf: Self.volumes[0], names: ["p0.jpg"], isAutomatic: true)
        model.offline.putPages(of: other, count: 1, bytes: 1)
        XCTAssertEqual(library.volumes(of: "S").count, 3)
        XCTAssertEqual(library.browseBuilds, builds)
    }

    /// The reader leads to another book only when that can be read.
    func testAnOpenReaderStaysWhenTheOtherBookIsDamaged() async throws {
        model.openWork(Self.volumes[0])
        let reader = try XCTUnwrap(model.openReader)
        let hop = ReaderHop(path: Self.volume, page: 18)
        XCTAssertFalse(model.openBook(hop))
        for (count, automatic) in Self.parts {
            try save(count, automatic: automatic)
            XCTAssertFalse(model.openBook(hop), "\(count) of 20, automatic: \(automatic)")
            XCTAssertEqual(model.openReader, reader)
        }
        try save(20, automatic: true)
        XCTAssertTrue(model.openBook(hop))
        let session = try await presented()
        XCTAssertEqual(session.counterText, "19 / 20")
        session.close()
    }

    /// The button on its tile takes over what the app has kept: there is
    /// nothing left to fetch, and nothing went wrong.
    func testDownloadingAWholeCopyMakesItTheUsers() async throws {
        try save(20, automatic: true)
        XCTAssertEqual(library.leafPaths(under: Self.volume), [Self.volume])
        model.offline.download(path: Self.volume, leaves: [Self.volume])
        let isOver = await eventually { self.model.offline.downloading.isEmpty }
        XCTAssertTrue(isOver)
        XCTAssertEqual(model.offline.toast, "DL完了")
        XCTAssertEqual(model.offline.buttonState(Self.volume, leaves: [Self.volume]), .complete)
        XCTAssertEqual(model.offline.records[Self.volume]?.cachedCount, 20)
    }
}
