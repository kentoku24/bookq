import BookqCore
import Combine
import os
import UIKit
import XCTest
@testable import Bookq

/// ReaderSession (spec 2026-12-15 §6.2): loading and resume, turns and the
/// book edges, chapter banners, progress save semantics, layout-mode
/// changes, chrome auto-hide and the engine contract. Works are built from
/// a synthetic tree, so only the listing tests touch the (stubbed) network.
@MainActor
final class ReaderSessionTests: XCTestCase {
    nonisolated private static let scope = "reader-session.test|anon"
    private static let portrait = CGSize(width: 390, height: 844)
    private static let landscape = CGSize(width: 844, height: 390)

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var root: URL!

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "ReaderSessionTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        UserDefaults.standard.removeObject(forKey: "bookq_progress_v1:\(Self.scope)")
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderSessionTests-\(UUID().uuidString)", isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        // Unconfigured pipeline: prefetch is accepted and does nothing.
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 8 * 1024 * 1024, aspectRatioFile: nil)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: "bookq_progress_v1:\(Self.scope)")
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Fixtures

    private static func leaf(_ name: String, pages: Int) -> TreeNode {
        TreeNode(name: name, type: "folder", children: (0..<pages).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })
    }

    /// Lib/Series/{ch1: 3 pages, ch2: 2 pages} concatenate as chapters
    /// (depth ≥ 2), and so do Lib/Many/c1…c9 (1 page each); Other (4 pages) is a single-chapter work, Long
    /// (10 pages) one wide enough for the whole prefetch window.
    private static var tree: [TreeNode] {
        [
            TreeNode(name: "Lib", type: "folder", children: [
                TreeNode(name: "Series", type: "folder", children: [
                    leaf("ch1", pages: 3), leaf("ch2", pages: 2),
                ]),
                TreeNode(name: "Many", type: "folder",
                         children: (1...9).map { leaf("c\($0)", pages: 1) }),
            ]),
            leaf("Other", pages: 4),
            leaf("Long", pages: 10),
        ]
    }

    private func makeSession(_ path: String, api: BookqAPI? = StubURLProtocol.api(),
                             fromStart: Bool = false,
                             external: ExternalDisplayStore? = nil,
                             engine: RecordingEngine? = nil) -> ReaderSession {
        let session = ReaderSession(
            path: path,
            deps: .init(api: api, tree: Self.tree, progress: progress, offline: offline,
                        originalImages: false, external: external, pipeline: pipeline),
            prefs: prefs, startFromBeginning: fromStart)
        session.engine = engine
        return session
    }

    private func loaded(_ path: String, viewport: CGSize = ReaderSessionTests.portrait,
                        api: BookqAPI? = StubURLProtocol.api(), fromStart: Bool = false,
                        external: ExternalDisplayStore? = nil,
                        engine: RecordingEngine? = nil) async -> ReaderSession {
        let session = makeSession(path, api: api, fromStart: fromStart,
                                  external: external, engine: engine)
        await session.load(viewport: viewport)
        return session
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("condition not met within \(timeout)s", file: file, line: line)
    }

    // MARK: - Loading and resume

    /// The file may have been mended since the book was open last. (The
    /// page is the last of the book, out of the prefetch's reach.)
    func testReopeningABookAsksForItsUnreadablePagesAgain() async throws {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        pipeline.configure(ImagePipeline.Configuration(scope: Self.scope, fetch: { url, _ in
            if url.lastPathComponent == "p09.jpg" { asked.withLock { $0 += 1 } }
            throw APIError.status(404)
        }))
        let first = await loaded("Long")
        let request = try XCTUnwrap(first.pageRequest(9))
        for _ in 0..<3 { _ = try? await pipeline.image(request) }
        XCTAssertEqual(asked.withLock { $0 }, 2)
        first.close()

        // Another book does not count as opening this one again.
        await loaded("Other").close()
        _ = try? await pipeline.image(request)
        XCTAssertEqual(asked.withLock { $0 }, 2)

        let second = await loaded("Long")
        _ = try? await pipeline.image(try XCTUnwrap(second.pageRequest(9)))
        XCTAssertEqual(asked.withLock { $0 }, 3)
        second.close()
    }

    func testSingleChapterResumesSavedPage() async {
        progress.record(path: "Other", page: 2, total: 4)
        let s = await loaded("Other")
        XCTAssertEqual(s.loadState, .ready)
        XCTAssertEqual(s.currentIdx, 2)
        XCTAssertEqual(s.currentSpread, 2)
        XCTAssertEqual(s.counterText, "3 / 4")
        XCTAssertEqual(s.workTitle, "Other")
        XCTAssertNil(s.chapterTitle)
        XCTAssertTrue(s.chromeVisible, "chrome is shown on open")
    }

    func testCrossChapterResumesClickedChapterLocalPage() async throws {
        progress.record(path: "Lib/Series/ch2", page: 1, total: 2)
        let s = await loaded("Lib/Series/ch2")
        let work = try XCTUnwrap(s.work)
        XCTAssertTrue(work.isCrossChapter)
        XCTAssertEqual(work.chapterInfo(at: s.currentIdx).chapterIdx, 1)
        XCTAssertEqual(s.counterText, "2 / 2")
        XCTAssertEqual(s.chapterTitle, "ch2")
        XCTAssertEqual(s.workTitle, "Series")
    }

    func testStartFromBeginningIgnoresSavedPosition() async throws {
        progress.record(path: "Lib/Series/ch2", page: 1, total: 2)
        let s = await loaded("Lib/Series/ch2", fromStart: true)
        let work = try XCTUnwrap(s.work)
        XCTAssertEqual(work.chapterInfo(at: s.currentIdx).chapterIdx, 1)
        XCTAssertEqual(work.chapterInfo(at: s.currentIdx).localIdx, 0)
        XCTAssertEqual(s.counterText, "1 / 2")
    }

    func testEmptyChapterIsListedFromImagesAPI() async {
        StubURLProtocol.handler = { req in
            req.url?.path == "/api/v1/images"
                ? StubURLProtocol.json(["folder": "Loose", "images": ["a.jpg", "b.jpg"]])
                : StubURLProtocol.json([:], status: 404)
        }
        let s = await loaded("Loose")
        XCTAssertEqual(s.loadState, .ready)
        XCTAssertEqual(s.counterText, "1 / 2")
        XCTAssertEqual(s.pageURL(1)?.path, "/view/Loose/b.jpg")
    }

    func testDownloadedWorkOpensWhenListingFails() async throws {
        StubURLProtocol.failWith = .notConnectedToInternet
        let names = ["a.jpg", "b.jpg", "c.jpg"]
        try FileManager.default.createDirectory(at: offline.dirURL(for: "Loose"),
                                                withIntermediateDirectories: true)
        for name in names {
            try Data([0xFF]).write(to: offline.fileURL(folder: "Loose", name: name))
        }
        offline.testPut(OfflineStore.LeafRecord(
            folder: "Loose", pageCount: 3, cachedCount: 3, bytes: 3, thumb: names[0],
            names: names, addedAt: 1, lastReadAt: 1))
        let s = await loaded("Loose")
        XCTAssertEqual(s.loadState, .ready)
        XCTAssertEqual(s.counterText, "1 / 3")
    }

    /// The server lists a damaged file, and an empty folder, without a page,
    /// and knows no folder inside a damaged archive: a whole copy opens, a
    /// part of one does not, and nothing else changes.
    func testAWholeCopyStandsInForAListingWithoutPages() async throws {
        let names = ["a.jpg", "b.jpg", "c.jpg"]
        let empty = StubURLProtocol.json(["folder": "Loose", "images": [String]()])
        let unknown = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = {
            $0.url?.query?.contains("Loose") == true ? empty : unknown
        }
        func save(_ count: Int) throws {
            for leaf in ["Loose", "Book.zip/ch1"] {
                try FileManager.default.createDirectory(at: offline.dirURL(for: leaf),
                                                        withIntermediateDirectories: true)
                for name in names.prefix(count) {
                    try Data([0xFF]).write(to: offline.fileURL(folder: leaf, name: name))
                }
                offline.testPut(.init(folder: leaf, pageCount: 3, cachedCount: count,
                                      bytes: Int64(count), thumb: "a.jpg", names: names,
                                      addedAt: 1, lastReadAt: 1))
            }
        }
        let isUnknown = ReaderSession.LoadState.failed("フォルダが見つかりません (HTTP 404)")
        for count in 0...3 {
            if count > 0 { try save(count) }
            for (leaf, without) in [("Loose", ReaderSession.LoadState.empty), ("Book.zip/ch1", isUnknown)] {
                let s = await loaded(leaf)
                XCTAssertEqual(s.loadState, count == 3 ? .ready : without, "\(leaf), \(count) of 3")
                if count == 3 { XCTAssertEqual(s.work?.images.map(\.name), names, leaf) }
                s.close()
            }
        }

        let listed = StubURLProtocol.json(["folder": "Loose", "images": ["b.jpg", "c.jpg", "d.jpg"]])
        StubURLProtocol.handler = { _ in listed }
        let whole = await loaded("Loose")
        XCTAssertEqual(whole.work?.images.map(\.name), ["b.jpg", "c.jpg", "d.jpg"])
        whole.close()
    }

    /// The server does not answer and only the first 40 of 200 pages are here,
    /// not the one being read: the book keeps its length and its place.
    func testPartOfADownloadKeepsTheLengthOfTheBook() async throws {
        let names = (1...200).map { String(format: "%03d.jpg", $0) }
        try FileManager.default.createDirectory(at: offline.dirURL(for: "Loose"),
                                                withIntermediateDirectories: true)
        for name in names.prefix(40) {
            try Data([0xFF]).write(to: offline.fileURL(folder: "Loose", name: name))
        }
        offline.testPut(.init(folder: "Loose", pageCount: 200, cachedCount: 40, bytes: 40,
                              thumb: names[0], names: names, addedAt: 1, lastReadAt: 1))
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 503) }
        for (n, failure) in [URLError.Code.timedOut, nil].enumerated() {
            StubURLProtocol.failWith = failure
            progress.record(path: "Loose", page: 150, total: 200)
            let s = await loaded("Loose")
            XCTAssertEqual(s.loadState, .ready, "\(n)")
            XCTAssertEqual(s.counterText, "151 / 200", "\(n)")
            XCTAssertEqual(s.work?.images.map(\.name), names, "\(n)")
            s.turn(.next)
            s.close()
            XCTAssertEqual(progress.entries["Loose"]?.page, 151, "\(n)")
            XCTAssertEqual(progress.entries["Loose"]?.total, 200, "\(n)")
        }

        // A record none of whose pages is here is no download.
        try FileManager.default.removeItem(at: offline.dirURL(for: "Loose"))
        let s = await loaded("Loose")
        XCTAssertEqual(s.loadState, .failed("サーバーエラー (HTTP 503)"))
    }

    func testListingFailureWithoutDownloadFails() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 404) }
        let s = await loaded("Loose")
        XCTAssertEqual(s.loadState, .failed("フォルダが見つかりません (HTTP 404)"))
        XCTAssertNil(s.work)
    }

    // MARK: - Page sizes (`/api/v1/images` `sizes`)

    /// A listing that carries sizes shapes the very first layout.
    func testListingSizesShapeFirstLayout() async {
        StubURLProtocol.handler = { req in
            req.url?.path == "/api/v1/images"
                ? StubURLProtocol.json(["folder": "Loose", "images": ["a.jpg", "b.jpg", "c.svg"],
                                        "sizes": [["w": 1200, "h": 1700],
                                                  ["w": 2400, "h": 1700], NSNull()]])
                : StubURLProtocol.json([:], status: 404)
        }
        let s = await loaded("Loose")
        XCTAssertEqual(s.loadState, .ready)
        XCTAssertEqual(s.aspectRatio(ofPage: 0), 1200.0 / 1700.0, accuracy: 1e-6)
        XCTAssertEqual(s.aspectRatio(ofPage: 1), 2400.0 / 1700.0, accuracy: 1e-6)
        XCTAssertEqual(s.aspectRatio(ofPage: 2), ReaderSession.defaultAspectRatio,
                       "a null size stays a guess")
    }

    /// Tree-built chapters carry names only: their sizes are asked for in
    /// the background, once, and re-fit the layout when they land.
    func testTreeChapterSizesArriveInBackground() async {
        // Built here, not in the handler: the handler runs on the URL
        // loading thread, and closures nested in it would inherit this
        // test's main-actor isolation.
        let names = (0..<4).map { String(format: "p%02d.jpg", $0) }
        let listing = StubURLProtocol.json([
            "folder": "Other", "images": names,
            "sizes": Array(repeating: ["w": 1500, "h": 1000], count: names.count),
        ])
        let notFound = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = { req in
            req.url?.path == "/api/v1/images" ? listing : notFound
        }
        let engine = RecordingEngine()
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Other", api: StubURLProtocol.api(host: host), engine: engine)
        await waitUntil(timeout: 3) { abs(s.aspectRatio(ofPage: 3) - 1.5) < 1e-6 }
        XCTAssertGreaterThanOrEqual(engine.geometryChanges, 1, "landed sizes re-fit the strip")
        XCTAssertEqual(listingFolders(host: host), ["Other"], "a single-chapter work asks once")

        // A decode that confirms the shape its cell was laid out with does
        // not relayout again; one that contradicts it does.
        s.pageDidLoad(0, aspectRatio: 1.5, laidOutAs: 1.5)
        let afterFirst = engine.geometryChanges
        s.pageDidLoad(2, aspectRatio: 1.5, laidOutAs: 1.5)
        XCTAssertEqual(engine.geometryChanges, afterFirst)
        s.pageDidLoad(3, aspectRatio: 1.5, laidOutAs: 0.7)
        XCTAssertEqual(engine.geometryChanges, afterFirst + 1,
                       "a cell laid out at a stale shape is re-fitted")
        s.close()
    }

    /// Sizes from a listing asked before a cache clear (or a logout, or a
    /// switch of server) are not recorded when the answer lands after it:
    /// the cleared ratios came back, for another server's pages too.
    func testSizesAskedBeforeAClearAreNotRecordedAfterIt() async {
        let names = (0..<4).map { String(format: "p%02d.jpg", $0) }
        let listing = StubURLProtocol.json([
            "folder": "Other", "images": names,
            "sizes": Array(repeating: ["w": 1500, "h": 1000], count: names.count),
        ])
        let notFound = StubURLProtocol.json([:], status: 404)
        let gate = AsyncGate()
        defer { gate.resume() }
        StubURLProtocol.asyncHandler = { req in
            guard req.url?.path == "/api/v1/images" else { return notFound }
            await gate.wait()
            return listing
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Other", api: StubURLProtocol.api(host: host))
        await waitUntil(timeout: 3) { self.listingFolders(host: host) == ["Other"] }
        await pipeline.clearDiskCache()
        gate.resume()
        await waitUntil(timeout: 3) { s.sizeAnswersHandled >= 1 }
        XCTAssertNotEqual(s.aspectRatio(ofPage: 3), 1.5, accuracy: 1e-6,
                          "the answer to a listing asked before the clear")
        // The leaf is not counted as sized: the next landing asks again.
        s.turn(.next)
        await waitUntil(timeout: 3) { abs(s.aspectRatio(ofPage: 3) - 1.5) < 1e-6 }
        XCTAssertEqual(listingFolders(host: host), ["Other", "Other"])
        s.close()
    }

    /// A cross-chapter work asks for the current chapter and its neighbours,
    /// and retries a partial answer once when the reader enters that chapter.
    func testCrossChapterAsksNeighboursAndRetriesOnEntry() async {
        let partial = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg", "p01.jpg"],
                                            "sizes": [["w": 10, "h": 15], NSNull()]])
        let notFound = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = { req in
            req.url?.path == "/api/v1/images" ? partial : notFound
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Series/ch1", api: StubURLProtocol.api(host: host))
        await waitUntil(timeout: 3) { self.listingFolders(host: host).count >= 2 }
        XCTAssertEqual(Set(listingFolders(host: host)), ["Lib/Series/ch1", "Lib/Series/ch2"])

        // Enter ch2 (ch1 has 3 pages): its partial answer is asked again.
        for _ in 0..<3 { s.turn(.next) }
        await waitUntil(timeout: 3) { self.listingFolders(host: host).count >= 3 }
        XCTAssertEqual(listingFolders(host: host).filter { $0 == "Lib/Series/ch2" }.count, 2)
        // Page turns inside the chapter never ask again.
        s.turn(.next)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(listingFolders(host: host).count, 3)
        s.close()
    }

    /// A partly downloaded chapter opened online waits for the listing
    /// even past the 4 s cap: capped, a slow server opened a short chapter
    /// of only the saved pages. A fully downloaded one, or any offline,
    /// still opens from the saved pages after the cap.
    func testPartialDownloadOnlineWaitsForTheListing() async throws {
        let names = ["a.jpg", "b.jpg", "c.jpg"]
        let slow = StubURLProtocol.json(["folder": "Loose", "images": names])
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/images" { Thread.sleep(forTimeInterval: 4.5) }
            return slow
        }
        try FileManager.default.createDirectory(at: offline.dirURL(for: "Loose"),
                                                withIntermediateDirectories: true)
        try Data([1]).write(to: offline.fileURL(folder: "Loose", name: "a.jpg"))
        offline.testPut(.init(folder: "Loose", pageCount: 3, cachedCount: 1, bytes: 1,
                              thumb: "a.jpg", names: names, addedAt: 1, lastReadAt: 1))
        XCTAssertFalse(offline.isFullyDownloaded(leaf: "Loose"))
        let s = await loaded("Loose")
        XCTAssertEqual(s.loadState, .ready)
        XCTAssertEqual(s.work?.images.count, 3, "the whole chapter, not the saved page")
        s.close()
    }

    /// A server that sends no `sizes` key at all (this tree's server): the
    /// first batch (the chapter and its neighbours) is asked, then the
    /// retry on entering the next chapter — still no key — ends the asking
    /// for the session. A first answer alone decides nothing: #735 leaves
    /// the key out of a folder it has not measured yet, and the retry is
    /// what picks its sizes up. Archives and PDFs are never asked.
    func testServerWithoutSizesStopsBeingAskedInTheSession() async {
        let noSizes = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg", "p01.jpg"]])
        let notFound = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = { req in
            req.url?.path == "/api/v1/images" ? noSizes : notFound
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Series/ch1", api: StubURLProtocol.api(host: host))
        // The stub records a request before answering it: wait for the
        // answers themselves. Entering ch2 before its first answer lands
        // makes that ask a first one, not the retry.
        await waitUntil(timeout: 3) { s.answeredLeaves.contains("Lib/Series/ch2") }
        for _ in 0..<3 { s.turn(.next) }   // into ch2
        // Likewise, ch1 entered before the retry's answer lands would be
        // retried too.
        await waitUntil(timeout: 3) { s.sizesUnavailable }
        s.turn(.next)
        s.turn(.previous)
        s.turn(.previous)                  // back into ch1, then ch2 again
        s.turn(.next)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(listingFolders(host: host),
                       ["Lib/Series/ch1", "Lib/Series/ch2", "Lib/Series/ch2"],
                       "the batch, one retry on entering ch2, then nothing")
        s.close()

        XCTAssertTrue(ReaderSession.isArchiveLeaf("Lib/Book.CBZ"))
        XCTAssertTrue(ReaderSession.isArchiveLeaf("Lib/Book.zip/sub"))
        XCTAssertTrue(ReaderSession.isArchiveLeaf("scan.pdf"))
        XCTAssertFalse(ReaderSession.isArchiveLeaf("Lib/Series/ch1"))
        XCTAssertFalse(ReaderSession.isArchiveLeaf("Lib/zip"))
    }

    /// Entering a chapter while its first ask is still on its way asks it
    /// again, but that ask is not a retry: its answer may come before the
    /// server measured the folder, so it must not end the asking.
    func testAnAskBeforeTheFirstAnswerIsNotARetry() async {
        let noSizes = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg", "p01.jpg"]])
        let notFound = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = { req in
            guard req.url?.path == "/api/v1/images" else { return notFound }
            if req.url?.query?.contains("ch2") == true { Thread.sleep(forTimeInterval: 0.3) }
            return noSizes
        }
        progress.record(path: "Lib/Series/ch1", page: 2, total: 3)
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Series/ch1", api: StubURLProtocol.api(host: host))
        s.turn(.next)                      // into ch2 before its first answer
        // All three answers handled, not just sent (each ch2 one takes 0.3 s).
        await waitUntil(timeout: 3) { s.sizeAnswersHandled >= 3 }
        // The two tasks race, so only the set of asks is fixed.
        XCTAssertEqual(listingFolders(host: host).sorted(),
                       ["Lib/Series/ch1", "Lib/Series/ch2", "Lib/Series/ch2"])
        XCTAssertFalse(s.sizesUnavailable, "two first answers decide nothing")
        s.close()
    }

    /// Jumping to far chapters asks each new chapter once and retries none,
    /// so an old server keeps being asked — one ask per new chapter, never
    /// more than the chapters. The first landing on a chapter asked before
    /// (as a neighbour) is a retry, and its answer — no key — ends it.
    func testJumpsToFarChaptersStopAskingAnOldServer() async {
        let noSizes = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg"]])
        let notFound = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = { req in
            req.url?.path == "/api/v1/images" ? noSizes : notFound
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Many/c1", api: StubURLProtocol.api(host: host))
        await jumpThroughManyAsking(s, host: host)
        s.goTo(page: manyPage(s, "c9"), animated: false)   // asked as c8's neighbour: the retry
        await waitUntil(timeout: 3) { s.sizesUnavailable }
        s.goTo(page: manyPage(s, "c3"), animated: false)   // never asked, and now never will be
        try? await Task.sleep(nanoseconds: 300_000_000)
        let asked = listingFolders(host: host).map { $0.replacingOccurrences(of: "Lib/Many/", with: "") }
        XCTAssertEqual(asked, ["c1", "c2", "c5", "c6", "c4", "c8", "c9", "c7", "c9"])
        s.close()
    }

    /// A server that sent the key once (#735) is never given up on: a
    /// retry that comes back without it (a folder still not measured) does
    /// not end the asking, as it would for an old server.
    func testAServerThatSentTheKeyIsNeverGivenUp() async {
        let partial = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg", "p01.jpg"],
                                            "sizes": [["w": 10, "h": 15], NSNull()]])
        let noSizes = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg", "p01.jpg"]])
        let notFound = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = { req in
            guard req.url?.path == "/api/v1/images" else { return notFound }
            return req.url?.query?.hasSuffix("ch1") == true ? partial : noSizes
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Series/ch1", api: StubURLProtocol.api(host: host))
        await waitUntil(timeout: 3) {
            s.answeredLeaves.contains("Lib/Series/ch1") && s.answeredLeaves.contains("Lib/Series/ch2")
        }
        for _ in 0..<3 { s.turn(.next) }   // into ch2: its retry, still no key
        // Handled, not just sent: before that the stop could not happen.
        await waitUntil(timeout: 3) { s.sizeAnswersHandled >= 3 }
        XCTAssertEqual(listingFolders(host: host).filter { $0 == "Lib/Series/ch2" }.count, 2)
        XCTAssertFalse(s.sizesUnavailable, "the server sent the key for ch1")
        s.close()
    }

    /// A keyed answer that lands after another task's answer stopped the
    /// asking lifts the stop: its sizes are kept and the asking goes on.
    func testAKeyedAnswerAfterTheStopLiftsIt() async {
        let noSizes = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg"]])
        let sized = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg"],
                                          "sizes": [["w": 10, "h": 15]]])
        let notFound = StubURLProtocol.json([:], status: 404)
        // c3's answer waits for the gate: the order is set, not timed.
        let c3Gate = AsyncGate()
        defer { c3Gate.resume() }
        StubURLProtocol.asyncHandler = { req in
            guard req.url?.path == "/api/v1/images" else { return notFound }
            if req.url?.query?.hasSuffix("c3") == true {
                await c3Gate.wait()
                return sized
            }
            return noSizes
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Many/c1", api: StubURLProtocol.api(host: host))
        await waitUntil(timeout: 3) { s.answeredLeaves.contains("Lib/Many/c2") }
        s.goTo(page: manyPage(s, "c3"), animated: false)   // c3 (held, sized), then c4
        s.goTo(page: manyPage(s, "c2"), animated: false)   // the retry of c2: no key
        await waitUntil(timeout: 3) { s.sizesUnavailable }
        XCTAssertFalse(listingFolders(host: host).contains("Lib/Many/c4"))
        c3Gate.resume()
        await waitUntil(timeout: 3) { !s.sizesUnavailable }
        await waitUntil(timeout: 3) { self.listingFolders(host: host).contains("Lib/Many/c4") }
        s.close()
    }

    /// A task stopped before it asked all its leaves gives their counts
    /// back: once a keyed answer lifts the stop, a leaf it never asked is
    /// asked again as a neighbour.
    func testAStoppedTaskGivesBackWhatItDidNotAsk() async {
        let noSizes = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg"]])
        let sized = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg"],
                                          "sizes": [["w": 10, "h": 15]]])
        let notFound = StubURLProtocol.json([:], status: 404)
        let c5Gate = AsyncGate()
        defer { c5Gate.resume() }
        StubURLProtocol.asyncHandler = { req in
            guard req.url?.path == "/api/v1/images" else { return notFound }
            if req.url?.query?.hasSuffix("c5") == true {
                await c5Gate.wait()
                return sized
            }
            return noSizes
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Many/c1", api: StubURLProtocol.api(host: host))
        await waitUntil(timeout: 3) { s.answeredLeaves.contains("Lib/Many/c2") }
        s.goTo(page: manyPage(s, "c5"), animated: false)   // c5 (held, sized), c6, c4
        s.goTo(page: manyPage(s, "c2"), animated: false)   // c2's retry stops it; c3 unasked
        await waitUntil(timeout: 3) { s.sizesUnavailable }
        XCTAssertFalse(listingFolders(host: host).contains("Lib/Many/c3"))
        XCTAssertFalse(listingFolders(host: host).contains("Lib/Many/c6"))
        c5Gate.resume()
        await waitUntil(timeout: 3) { !s.sizesUnavailable }  // c5's key lifts the stop
        await waitUntil(timeout: 3) { self.listingFolders(host: host).contains("Lib/Many/c4") }
        XCTAssertFalse(listingFolders(host: host).contains("Lib/Many/c3"))
        s.goTo(page: manyPage(s, "c4"), animated: false)   // c3 is c4's neighbour
        await waitUntil(timeout: 3) { self.listingFolders(host: host).contains("Lib/Many/c3") }
        s.close()
    }

    /// A task whose ask failed, and which finds the asking stopped by
    /// another task when it moves on, gives back the leaves it never
    /// asked — they are asked as neighbours once the stop is lifted.
    func testATaskThatFindsTheAskingStoppedGivesBackTheRest() async {
        let noSizes = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg"]])
        let sized = StubURLProtocol.json(["folder": "x", "images": ["p00.jpg"],
                                          "sizes": [["w": 10, "h": 15]]])
        let notFound = StubURLProtocol.json([:], status: 404)
        let failed = StubURLProtocol.json([:], status: 500)
        let c5Gate = AsyncGate(), c8Gate = AsyncGate()
        defer { c5Gate.resume(); c8Gate.resume() }
        StubURLProtocol.asyncHandler = { req in
            guard req.url?.path == "/api/v1/images" else { return notFound }
            let query = req.url?.query ?? ""
            if query.hasSuffix("c5") {               // held, then fails
                await c5Gate.wait()
                return failed
            }
            if query.hasSuffix("c8") {               // held, then lifts the stop
                await c8Gate.wait()
                return sized
            }
            return noSizes
        }
        let host = "sizes-\(UUID().uuidString.lowercased())"
        let s = await loaded("Lib/Many/c1", api: StubURLProtocol.api(host: host))
        await waitUntil(timeout: 3) { s.answeredLeaves.contains("Lib/Many/c2") }
        s.goTo(page: manyPage(s, "c5"), animated: false)   // c5 (fails), then c6, c4
        s.goTo(page: manyPage(s, "c8"), animated: false)   // c8 (sized), then c9, c7
        s.goTo(page: manyPage(s, "c2"), animated: false)   // c2's retry stops the asking
        await waitUntil(timeout: 3) { s.sizesUnavailable }
        c5Gate.resume()
        // c5's task found the asking stopped and gave c6 and c4 back.
        await waitUntil(timeout: 3) { s.sizeAsksFailed == 1 }
        XCTAssertTrue(s.sizesUnavailable)
        XCTAssertFalse(listingFolders(host: host).contains("Lib/Many/c6"))
        c8Gate.resume()
        await waitUntil(timeout: 3) { !s.sizesUnavailable }  // c8's key, after c5 failed
        await waitUntil(timeout: 3) { self.listingFolders(host: host).contains("Lib/Many/c7") }
        XCTAssertFalse(listingFolders(host: host).contains("Lib/Many/c6"), "given back, not asked")
        s.goTo(page: manyPage(s, "c5"), animated: false)   // c6 and c4 are its neighbours
        await waitUntil(timeout: 3) {
            let asked = self.listingFolders(host: host)
            return asked.contains("Lib/Many/c6") && asked.contains("Lib/Many/c4")
        }
        s.close()
    }

    /// Global index of a Lib/Many chapter's page (spacers sit between).
    private func manyPage(_ s: ReaderSession, _ chapter: String) -> Int {
        s.work?.images.firstIndex { !$0.isSpacer && $0.folder == "Lib/Many/\(chapter)" } ?? -1
    }

    /// Opened at Lib/Many/c1: jumps to c5 and c8, and waits until all 8 first
    /// answers (c1 c2, c5 c6 c4, c8 c9 c7) have been handled.
    private func jumpThroughManyAsking(_ s: ReaderSession, host: String) async {
        await waitUntil(timeout: 3) { s.answeredLeaves.contains("Lib/Many/c2") }
        s.goTo(page: manyPage(s, "c5"), animated: false)
        await waitUntil(timeout: 3) { s.answeredLeaves.contains("Lib/Many/c4") }
        s.goTo(page: manyPage(s, "c8"), animated: false)
        await waitUntil(timeout: 3) { s.answeredLeaves.contains("Lib/Many/c7") }
        XCTAssertFalse(s.sizesUnavailable, "first answers alone decide nothing")
        XCTAssertEqual(s.sizeAnswersHandled, 8)
    }

    /// `/api/v1/images` folders asked of `host`, in request order.
    private func listingFolders(host: String) -> [String] {
        StubURLProtocol.requests.compactMap { rec -> String? in
            guard let url = rec.request.url, url.host == host,
                  url.path == "/api/v1/images" else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "folder" }?.value
        }
    }

    func testNoServerFails() async {
        let s = await loaded("Other", api: nil)
        XCTAssertEqual(s.loadState, .failed("未接続"))
    }

    func testLoadAsksEngineToLayOutAtResumeSpread() async {
        progress.record(path: "Other", page: 3, total: 4)
        let engine = RecordingEngine()
        _ = await loaded("Other", engine: engine)
        XCTAssertEqual(engine.reloads, [3])
        XCTAssertTrue(engine.scrolls.isEmpty)
    }

    // MARK: - Turning and the edges

    func testTurnMovesOneSpreadAndHidesChrome() async {
        let s = await loaded("Other")
        XCTAssertTrue(s.chromeVisible)
        s.turn(.next)
        XCTAssertEqual(s.currentIdx, 1)
        XCTAssertEqual(s.counterText, "2 / 4")
        XCTAssertFalse(s.chromeVisible, "the first page turn hides the chrome")
        s.toggleChrome()
        XCTAssertTrue(s.chromeVisible)
        s.turn(.previous)
        XCTAssertEqual(s.counterText, "1 / 4")
        XCTAssertFalse(s.chromeVisible)
    }

    func testRapidTurnsAdvanceFromTargetSpread() async {
        let engine = RecordingEngine()
        let s = await loaded("Other", engine: engine)
        // The engine never settles in between: each tap still counts.
        s.turn(.next)
        s.turn(.next)
        s.turn(.next)
        XCTAssertEqual(s.currentSpread, 3)
        XCTAssertEqual(engine.scrolls, [.init(spread: 1, animated: true),
                                        .init(spread: 2, animated: true),
                                        .init(spread: 3, animated: true)])
    }

    func testPageTurnAnimationOffTurnsWithoutAnimation() async {
        prefs.pageTurnAnimation = false
        let engine = RecordingEngine()
        let s = await loaded("Other", engine: engine)
        s.turn(.next)
        XCTAssertEqual(engine.scrolls, [.init(spread: 1, animated: false)])
        // A non-animated turn lands at once: the save follows without a settle.
        await waitUntil(timeout: 3) { self.progress.entries["Other"]?.page == 1 }
    }

    func testEndOfBookSetsEndReachedFirstPageDoesNot() async {
        let s = await loaded("Other")
        s.turn(.previous)
        XCTAssertEqual(s.currentIdx, 0)
        XCTAssertFalse(s.endReached)
        for _ in 0..<3 { s.turn(.next) }
        XCTAssertEqual(s.currentIdx, 3)
        XCTAssertFalse(s.endReached)
        s.turn(.next)
        XCTAssertEqual(s.currentIdx, 3)
        XCTAssertTrue(s.endReached)
        s.turn(.previous)
        XCTAssertEqual(s.currentIdx, 3)
        XCTAssertFalse(s.endReached)
    }

    // MARK: - Volume after volume, and the end

    /// A loaded reader over folders of pages, "S/A" with its page count.
    /// `isBroken` is asked for each volume, `now` is the reader's clock.
    private func readingVolumes(_ volumes: [(path: String, pages: Int)], from path: String,
                                isBroken: @escaping (String) -> Bool = { _ in false },
                                viewport: CGSize = ReaderSessionTests.portrait,
                                now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
                                clock: ManualClock? = nil)
        async -> ReaderSession {
        var folders: [String] = []
        for volume in volumes where !folders.contains(ServerPath.parent(of: volume.path)) {
            folders.append(ServerPath.parent(of: volume.path))
        }
        let tree = folders.map { folder in
            TreeNode(name: folder, type: "folder", children: volumes
                .filter { ServerPath.parent(of: $0.path) == folder }
                .map { Self.leaf(ServerPath.components($0.path).last!, pages: $0.pages) })
        }
        var deps = ReaderSession.Dependencies(
            api: StubURLProtocol.api(), tree: tree, progress: progress, offline: offline,
            originalImages: false, external: nil, pipeline: pipeline,
            readingOrder: { ReadingOrder(for: $0, in: tree, isBroken: isBroken) }, now: now)
        if let clock { deps.sleep = { _ in try await clock.sleep(0.5) } }
        let session = ReaderSession(path: path, deps: deps, prefs: prefs)
        await session.load(viewport: viewport)
        XCTAssertEqual(session.loadState, .ready)
        return session
    }

    func testTheLastPageTurnsIntoTheNextVolume() async {
        // Nothing passed in: the order comes from the tree.
        let tree = [TreeNode(name: "Series", type: "folder",
                             children: [Self.leaf("vol1", pages: 3), Self.leaf("vol2", pages: 2)])]
        let s = ReaderSession(
            path: "Series/vol1",
            deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress, offline: offline,
                        originalImages: false, external: nil, pipeline: pipeline),
            prefs: prefs)
        await s.load(viewport: Self.portrait)
        s.turn(.next)
        s.turn(.next)
        XCTAssertEqual(s.counterText, "3 / 3")
        XCTAssertNil(s.chapterBanner)
        s.turn(.next)
        XCTAssertEqual(s.counterText, "1 / 2")
        XCTAssertEqual(s.chapterBanner, "vol2")
        XCTAssertFalse(s.endReached)
        s.turn(.previous)
        XCTAssertEqual(s.counterText, "3 / 3")
        s.turn(.next)
        s.turn(.next)
        XCTAssertEqual(s.counterText, "2 / 2")
        s.flush()
        XCTAssertEqual(progress.entries["Series/vol2"]?.page, 1)
        XCTAssertEqual(progress.entries["Series/vol2"]?.total, 2)
        XCTAssertEqual(progress.entries["Series/vol1"]?.total, 3)
        XCTAssertEqual(progress.entries["Series/vol1"]?.page, 2)
    }

    /// However quickly the reader goes on, by taps or by swipes that overtake
    /// each other, and also from a volume that opened at its last page. Of a
    /// pair the page on the right is stored, and both have been read.
    func testAVolumeReadToItsEndIsFinishedAtOnce() async throws {
        let (upright, onItsSide) = (Self.portrait, Self.landscape)
        let ways: [(String, pages: Int, left: Int, CGSize, (ReaderSession) -> Void)] = [
            ("taps", 3, 2, upright, { s in for _ in 0..<3 { s.turn(.next) } }),
            ("one page", 1, 0, upright, { $0.turn(.next) }),
            ("swipes", 3, 2, upright, { [unowned self] s in
                for page in 1...3 { drag(s, over: [page]) }
                s.engineWillBeginDragging()
            }),
            ("one page, a swipe", 1, 0, upright, { [unowned self] in swipe($0, over: 1) }),
            ("one long swipe", 3, 2, upright, { [unowned self] in swipe($0, over: 1, 2, 3) }),
            ("a button", 1, 0, upright, { $0.goToNextChapter() }),
            ("taps, pairs", 4, 2, onItsSide, { s in for _ in 0..<2 { s.turn(.next) } }),
            ("swipes, pairs", 4, 2, onItsSide, { [unowned self] s in
                for spread in 1...2 { swipe(s, over: spread) }
            }),
            ("one long swipe, pairs", 4, 2, onItsSide, { [unowned self] in swipe($0, over: 1, 2) }),
        ]
        for (n, (way, pages, page, viewport, readOn)) in ways.enumerated() {
            let s = await readingVolumes([("S\(n)/a", pages), ("S\(n)/b", 5)], from: "S\(n)/a",
                                         viewport: viewport)
            XCTAssertNil(progress.entries["S\(n)/a"], way)
            readOn(s)
            XCTAssertEqual(s.chapterTitle, "b", way)
            let left = try XCTUnwrap(progress.entries["S\(n)/a"], way)
            XCTAssertEqual(left.page, page, way)
            XCTAssertEqual(left.total, pages, way)
            XCTAssertTrue(left.isFinished, way)
            s.close()
            XCTAssertEqual(progress.entries["S\(n)/b"]?.page, 0, way)
        }
    }

    /// Off to another volume from the middle of one: it stays at that page.
    func testAVolumeLeftInTheMiddleIsNotFinished() async throws {
        let ways: [(String, (ReaderSession) -> Void)] = [
            ("overview, bookmark", { $0.goTo(page: $0.work!.images.count - 2, animated: false) }),
            ("button", { $0.goToNextChapter() }),
            ("札", { $0.followElsewhere() }),
        ]
        for (n, (way, leave)) in ways.enumerated() {
            let (a, b) = ("S\(n)/a", "S\(n)/b")
            let base = 10_000 * (n + 1)
            let s = await readingVolumes([(a, 3), (b, 2)], from: a)
            s.turn(.next)
            // The page all of them lead to, read there a moment ago.
            progress.mergeRemote(path: b, page: 0, total: 2, ts: base)
            progress.nowMs = { base + 100 }
            leave(s)
            XCTAssertEqual(s.chapterTitle, "b", way)
            let left = try XCTUnwrap(progress.entries[a], way)
            XCTAssertEqual(left.page, 1, way)
            XCTAssertFalse(left.isFinished, way)
            s.flush()
            XCTAssertEqual(progress.lastRead?.path, b, "\(way): it is read now")
            XCTAssertEqual(progress.entries[b]?.isFinished, false, way)

            guard s.wayBack != nil else { s.close(); continue }
            XCTAssertEqual(way, "札")
            s.goBack()
            XCTAssertEqual(s.counterText, "2 / 3")
            s.close()
            XCTAssertEqual(progress.lastRead?.path, a)
            XCTAssertEqual(progress.entries[a]?.isFinished, false)
            XCTAssertEqual(progress.entries[b]?.isFinished, false)
        }
    }

    /// Volumes that are only gone past keep where they were read to.
    func testAVolumePassedByIsNotRead() async throws {
        let volumes = [("S/a", 3), ("S/b", 9), ("S/c", 1), ("S/d", 3)]
        progress.mergeRemote(path: "S/b", page: 5, total: 9, ts: 1000)
        let s = await readingVolumes(volumes, from: "S/a")
        for _ in 0..<3 { s.goToNextChapter() }
        XCTAssertEqual(s.chapterTitle, "d")
        s.close()
        XCTAssertEqual(progress.entries["S/a"]?.page, 0)
        XCTAssertEqual(progress.entries["S/b"]?.page, 5)
        XCTAssertNil(progress.entries["S/c"])

        // A finger takes the strip into b and back again.
        let peeking = await readingVolumes(volumes, from: "S/a")
        drag(peeking, over: [1])
        drag(peeking, over: [2])
        drag(peeking, over: [3, 2])
        XCTAssertEqual(peeking.counterText, "3 / 3")
        peeking.close()
        XCTAssertEqual(progress.entries["S/a"]?.isFinished, true)
        XCTAssertEqual(progress.entries["S/b"]?.page, 5)
        XCTAssertEqual(progress.entries["S/b"]?.ts, 1000)
    }

    /// Who turns into a volume and straight back has only looked in, with a
    /// finger or without, from either side: it keeps where it was read to.
    func testAVolumeLookedIntoIsNotRead() async throws {
        let volumes = [("S/a", 3), ("S/b", 9), ("S/c", 1)]
        // The spread the look starts from, and the first one of b on that side.
        for (from, here, there) in [("S/a", 2, 3), ("S/c", 12, 11)] {
            let step = there - here
            let into: TapIntent = step > 0 ? .next : .previous
            let back: TapIntent = step > 0 ? .previous : .next
            let looks: [(String, (ReaderSession) -> Void)] = [
                ("taps", { $0.turn(into); $0.turn(back) }),
                ("one finger", { [unowned self] in drag($0, over: [there, here]) }),
                ("two swipes", { [unowned self] in swipe($0, over: there); swipe($0, over: here) }),
                ("two swipes that do not land", { [unowned self] in
                    drag($0, over: [there])
                    drag($0, over: [here])
                }),
                ("a swipe and a tap", { [unowned self] in drag($0, over: [there]); $0.turn(back) }),
                ("a tap and a long swipe", { [unowned self] in
                    $0.turn(into)
                    drag($0, over: [there + step, there, here])
                }),
                ("the device turned", {
                    $0.turn(into)
                    $0.viewportChanged(Self.landscape)
                    $0.turn(back)
                }),
                ("a jump", { $0.turn(into); $0.goTo(page: $0.work!.spreads[here][0], animated: false) }),
                ("twice", { for _ in 1...2 { $0.turn(into); $0.turn(back) } }),
                ("a look, then one finger", { [unowned self] in
                    $0.turn(into)
                    $0.turn(back)
                    drag($0, over: [there, here])
                }),
                ("a finger on the strip that still slides back", { [unowned self] in
                    $0.turn(into)
                    $0.turn(back)
                    swipe($0, over: there, here)
                    swipe($0, over: there, here)
                }),
            ]
            for (way, look) in looks {
                let what = "\(way), from \(from)"
                progress.mergeRemote(path: "S/b", page: 5, total: 9, ts: 1000)
                let s = await readingVolumes(volumes, from: from)
                s.goToChapterEnd()
                XCTAssertEqual(s.currentSpread, here, what)
                let page = s.currentIdx
                look(s)
                XCTAssertEqual(s.currentIdx, page, what)
                s.close()
                XCTAssertEqual(progress.entries["S/b"]?.page, 5, what)
                XCTAssertEqual(progress.entries["S/b"]?.ts, 1000, what)
                XCTAssertEqual(progress.entries["S/b"]?.isFinished, false, what)
                XCTAssertEqual(progress.lastRead?.path, from, what)
            }
        }
    }

    /// Out of a volume of one page a finger gets at once, without having
    /// gone on if it turns back.
    func testAFingerThatTurnsBackDoesNotEndALook() async {
        let s = await readingVolumes([("S/a", 2), ("S/b", 1), ("S/c", 2)], from: "S/a")
        s.goToChapterEnd()
        s.turn(.next)
        XCTAssertEqual(s.chapterTitle, "b")
        swipe(s, over: 3, 2)
        XCTAssertNil(progress.entries["S/b"])
        s.turn(.previous)
        s.close()
        XCTAssertNil(progress.entries["S/b"])
        XCTAssertEqual(progress.entries["S/a"]?.isFinished, true)
    }

    /// The way back out of a volume is no time spent in it, nor does it count
    /// for one that the finger comes back to. On the way on, the volume has
    /// been read.
    func testAFingerOnItsWayBackIsNoTimeSpentThere() async throws {
        let clock = ManualClock()
        func pass(_ seconds: TimeInterval) async {
            for _ in 1...3 { await Task.yield() }
            clock.advance(by: seconds)
            for _ in 1...5 { await Task.yield() }
        }
        /// Turned on into b 0.3 s ago, and under a finger.
        func lookingIn(_ n: Int) async -> (ReaderSession, RecordingEngine) {
            progress.mergeRemote(path: "S\(n)/b", page: 1, total: 2, ts: 1000)
            let s = await readingVolumes([("S\(n)/a", 1), ("S\(n)/b", 2)], from: "S\(n)/a", clock: clock)
            let engine = RecordingEngine()
            s.engine = engine
            s.turn(.next)
            await pass(0.3)
            engine.isStripHeld = true
            return (s, engine)
        }
        func assertUnread(_ n: Int, _ what: String, line: UInt = #line) {
            XCTAssertEqual(progress.entries["S\(n)/b"]?.page, 1, what, line: line)
            XCTAssertEqual(progress.entries["S\(n)/b"]?.ts, 1000, what, line: line)
        }

        let (back, engine) = await lookingIn(0)
        drag(back, over: [0])
        await pass(0.3)
        assertUnread(0, "on the way")
        back.flush()
        assertUnread(0, "the app went away meanwhile")
        engine.isStripHeld = false
        back.engineDidSettle(on: 0)
        await pass(0.6)
        assertUnread(0, "landed")
        back.close()
        assertUnread(0, "closed")
        XCTAssertEqual(progress.lastRead?.path, "S0/a")

        let (staying, _) = await lookingIn(1)
        drag(staying, over: [0])
        await pass(0.1)
        staying.engineDidChangeSpread(1, userInitiated: true)
        staying.engineDidSettle(on: 1)
        await pass(0.4)
        assertUnread(1, "0.4 s after it came back")
        await pass(0.2)
        XCTAssertEqual(progress.entries["S1/b"]?.page, 0)
        staying.close()

        let (goingOn, _) = await lookingIn(2)
        drag(goingOn, over: [2])
        await pass(0.3)
        XCTAssertEqual(progress.entries["S2/b"]?.page, 0)
        goingOn.close()

        // Which way the finger goes shows only at the midpoint.
        for (n, landing) in [(3, 0), (4, 1)] {
            let (s, engine) = await lookingIn(n)
            s.engineWillBeginDragging()
            await pass(0.3)
            assertUnread(n, "short of the midpoint")
            s.flush()
            assertUnread(n, "the app went away meanwhile")
            engine.isStripHeld = false
            s.flush()
            assertUnread(n, "let go, and gliding")
            s.engineDidSettle(on: landing)
            await pass(0.4)
            assertUnread(n, "0.4 s after it landed")
            await pass(0.2)
            if landing == 0 { assertUnread(n, "back") } else { XCTAssertEqual(progress.entries["S\(n)/b"]?.page, 0) }
            s.close()
        }
        let (slowlyOn, itsEngine) = await lookingIn(5)
        slowlyOn.engineWillBeginDragging()
        await pass(0.3)
        assertUnread(5, "short of the midpoint")
        slowlyOn.engineDidChangeSpread(2, userInitiated: true)
        XCTAssertTrue(slowlyOn.engine === itsEngine)
        slowlyOn.flush()
        XCTAssertEqual(progress.entries["S5/b"]?.page, 0)
        slowlyOn.close()
        // The book is closed where it is.
        let (closing, _) = await lookingIn(6)
        closing.engineWillBeginDragging()
        closing.close()
        XCTAssertEqual(progress.entries["S6/b"]?.page, 0)
        XCTAssertEqual(progress.lastRead?.path, "S6/b")

        // A tap that overtakes the swipe is no finger's way any more.
        let tapping = await readingVolumes([("S8/a", 2), ("S8/b", 2)], from: "S8/a", clock: clock)
        let sliding = RecordingEngine()
        tapping.engine = sliding
        drag(tapping, over: [1])
        tapping.turn(.next)
        XCTAssertEqual(tapping.chapterTitle, "b")
        tapping.flush()
        XCTAssertEqual(progress.entries["S8/b"]?.page, 0)
        tapping.close()

        // A volume that is being read is saved under a finger, too.
        let reading = await readingVolumes([("S7/a", 2), ("S7/b", 1)], from: "S7/a", clock: clock)
        reading.turn(.next)
        await pass(0.3)
        reading.engineWillBeginDragging()
        await pass(0.3)
        XCTAssertEqual(progress.entries["S7/a"]?.page, 1)
        reading.close()
    }

    /// Opened at the second page of a pair: the finger brings that one back,
    /// not the first.
    func testAFingerThatTurnsBackKeepsThePageOfThePair() async throws {
        progress.mergeRemote(path: "S/a", page: 3, total: 6, ts: 1000)
        let s = await readingVolumes([("S/a", 6), ("S/b", 2)], from: "S/a", viewport: Self.landscape)
        XCTAssertEqual(s.work?.spreads.prefix(3), [[0, 1], [2, 3], [4, 5]])
        XCTAssertEqual(s.currentIdx, 3)
        swipe(s, over: 2, 1)
        XCTAssertEqual(s.currentIdx, 3)
        drag(s, over: [2])
        s.engineDidSettle(on: 1)
        XCTAssertEqual(s.currentIdx, 3)
        s.close()
        XCTAssertEqual(progress.entries["S/a"]?.page, 3)
        XCTAssertEqual(progress.entries["S/a"]?.ts, 1000)
    }

    /// With the cover alone, a volume of even length ends on a single page:
    /// the first one of the next is not beside it.
    func testAJumpFromTheLastPageToTheNextVolume() async throws {
        // All within one millisecond.
        let ms = progress.nowMs()
        progress.nowMs = { ms }
        let clock = ManualClock()
        progress.mergeRemote(path: "S/b", page: 0, total: 4, ts: 1000)
        let s = await readingVolumes([("S/a", 4), ("S/b", 4)], from: "S/a", viewport: Self.landscape,
                                     clock: clock)
        s.evidence.pins[0] = .apart
        s.regroup()
        XCTAssertEqual(s.work?.spreads.prefix(4), [[0], [1, 2], [3], [4, 5]])
        for _ in 1...2 { s.turn(.next) }
        XCTAssertEqual(s.chapterTitle, "a")
        s.goToNextChapter()
        XCTAssertEqual(s.currentSpread, 3)
        XCTAssertEqual(s.chapterTitle, "b")
        XCTAssertEqual(progress.entries["S/a"]?.page, 3)
        XCTAssertEqual(progress.entries["S/a"]?.isFinished, true)
        XCTAssertEqual(progress.lastRead?.path, "S/a")
        s.close()
        XCTAssertEqual(progress.lastRead?.path, "S/b")
    }

    /// The volume left and the one turned to are saved in one go, and may both
    /// bear the same millisecond.
    func testTheVolumeTurnedToIsTheNewestWithinOneMillisecond() async throws {
        let ways: [(String, (ReaderSession) -> Void)] = [("the app goes away", { $0.flush() }),
                                                         ("the book is closed", { $0.close() })]
        let start = progress.nowMs()
        for (n, (what, leave)) in ways.enumerated() {
            progress.nowMs = { start + n * 100_000 }
            let (a, b) = ("S\(n)/a", "S\(n)/b")
            let s = await readingVolumes([(a, 1), (b, 1)], from: a)
            drag(s, over: [1])
            leave(s)
            let left = try XCTUnwrap(progress.entries[a]), turnedTo = try XCTUnwrap(progress.entries[b])
            XCTAssertEqual(left.ts, progress.nowMs(), what)
            XCTAssertGreaterThan(turnedTo.ts, left.ts, what)
            XCTAssertEqual(progress.lastRead?.path, b, what)
            s.close()
        }
    }

    /// The app may be gone before a swipe lands. One that a finger still
    /// holds can go either way.
    func testASwipeThatStillSlidesAsTheAppGoesAwayHasLanded() async throws {
        // All within one millisecond.
        let ms = progress.nowMs()
        progress.nowMs = { ms }
        let s = await readingVolumes([("S/a", 2), ("S/b", 1)], from: "S/a")
        let engine = RecordingEngine()
        s.engine = engine
        for (spread, before, after) in [(1, ("S/a", 0), ("S/a", 1)), (2, ("S/a", 1), ("S/b", 0))] {
            engine.isStripHeld = true
            drag(s, over: [spread])
            s.flush()
            XCTAssertEqual(progress.entries[before.0]?.page, before.1)
            XCTAssertEqual(progress.lastRead?.path, before.0)
            engine.isStripHeld = false
            s.flush()
            XCTAssertEqual(progress.entries[after.0]?.page, after.1)
            XCTAssertEqual(progress.entries[after.0]?.isFinished, true)
            XCTAssertEqual(progress.lastRead?.path, after.0)
            s.engineDidSettle(on: spread)
        }
        s.close()
    }

    /// Another device reads on in the volume on screen, and a finger takes
    /// the strip out of it and back: nobody has read on here.
    func testNewsOfAVolumeOutlivesAFingerThatTurnsBack() async throws {
        for (n, (from, spread, beyond)) in [("a", 3, 2), ("c", 11, 12)].enumerated() {
            let (a, b, c) = ("S\(n)/a", "S\(n)/b", "S\(n)/c")
            let base = 10_000 * (n + 1)
            progress.nowMs = { base }
            let s = await readingVolumes([(a, 3), (b, 9), (c, 1)], from: "S\(n)/\(from)")
            s.goToChapterEnd()
            s.turn(from == "a" ? .next : .previous)
            XCTAssertEqual(s.currentSpread, spread)
            s.flush()
            XCTAssertEqual(progress.entries[b]?.page, from == "a" ? 0 : 8)
            progress.mergeRemote(path: b, page: 5, total: 9, ts: base + 1000)
            progress.nowMs = { base + 2000 }
            swipe(s, over: beyond, spread)
            XCTAssertEqual(s.chapterTitle, "b")
            s.close()
            XCTAssertEqual(progress.entries[b]?.page, 5, "from \(from)")
            XCTAssertEqual(progress.entries[b]?.ts, base + 1000, "from \(from)")
        }
    }

    /// Two volumes whose names differ only in how the server writes them.
    func testAVolumeIsNotItsNFCTwin() async throws {
        let (nfc, nfd) = ("S/\u{30AC}", "S/\u{30AB}\u{3099}")
        for pages in [1, 3] {
            for (from, to) in [(nfc, nfd), (nfd, nfc)] {
                UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
                progress = ReadingProgressStore(scopeProvider: { Self.scope })
                var ms = 1000
                progress.nowMs = { ms += 1; return ms }
                let s = await readingVolumes([(from, pages), (to, pages)], from: from)
                s.goToNextChapter()
                s.close()
                XCTAssertEqual(progress.entries[to]?.page, 0, "\(pages) pages")
                XCTAssertEqual(progress.entries[to]?.total, pages)
                XCTAssertTrue(ServerPath.same(try XCTUnwrap(progress.lastRead?.path), to), "\(pages) pages")
                XCTAssertEqual(progress.entries.count, 2)
            }
        }
    }

    /// Going on the same way is no look, nor is a turn in the volume, nor
    /// choosing it.
    func testAVolumeGoneThroughIsRead() async throws {
        for (n, (from, intent, isSwipe)) in [("a", TapIntent.next, false), ("a", .next, true),
                                             ("c", .previous, false), ("c", .previous, true)].enumerated() {
            let what = "from \(from), swipe \(isSwipe)"
            let s = await readingVolumes(["a", "b", "c"].map { ("S\(n)/\($0)", 1) }, from: "S\(n)/\(from)")
            for _ in 1...2 {
                if isSwipe {
                    swipe(s, over: s.currentSpread + (intent == .next ? 1 : -1))
                } else {
                    s.turn(intent)
                }
            }
            XCTAssertEqual(progress.entries["S\(n)/b"]?.isFinished, true, what)
            s.close()
        }

        // All of it within a millisecond.
        var ms = progress.nowMs() + 1000
        progress.nowMs = { ms += 1; return ms }
        let long = await readingVolumes([("L/a", 1), ("L/b", 1), ("L/c", 5)], from: "L/a")
        swipe(long, over: 1, 2)
        XCTAssertEqual(long.chapterTitle, "c")
        XCTAssertEqual(progress.entries["L/a"]?.isFinished, true)
        XCTAssertEqual(progress.entries["L/b"]?.isFinished, true)
        long.close()
        XCTAssertEqual(progress.lastRead?.path, "L/c")

        progress.mergeRemote(path: "T/b", page: 5, total: 9, ts: 1000)
        let s = await readingVolumes([("T/a", 1), ("T/b", 9)], from: "T/a")
        for intent in [TapIntent.next, .next, .previous, .previous] { s.turn(intent) }
        XCTAssertEqual(s.chapterTitle, "a")
        XCTAssertEqual(progress.entries["T/b"]?.page, 0)
        s.close()

        progress.mergeRemote(path: "U/b", page: 5, total: 9, ts: 1000)
        let chosen = await readingVolumes([("U/a", 1), ("U/b", 9)], from: "U/a")
        chosen.goToNextChapter()
        chosen.turn(.previous)
        XCTAssertEqual(chosen.chapterTitle, "a")
        XCTAssertEqual(progress.entries["U/b"]?.page, 0)
        chosen.close()

        // A key can still reach a closed reader.
        let closed = await readingVolumes([("V/a", 1), ("V/b", 1), ("V/c", 1)], from: "V/a")
        closed.close()
        for _ in 1...2 { closed.turn(.next) }
        XCTAssertEqual(closed.chapterTitle, "c")
        XCTAssertNil(progress.entries["V/b"])
    }

    /// A save on its way when the reader turns into a volume was meant for
    /// the one before.
    func testAVolumeIsSavedOnlyAfterItsOwnDelay() async throws {
        func arrivedWithASaveOnItsWay() async throws -> ReaderSession {
            progress.mergeRemote(path: "S/b", page: 5, total: 9, ts: 1000)
            let s = await readingVolumes([("S/a", 2), ("S/b", 9)], from: "S/a")
            s.goTo(page: 0, animated: false)
            s.flush()
            s.turn(.next)
            try await Task.sleep(for: .milliseconds(300))
            return s
        }
        let held = try await arrivedWithASaveOnItsWay()
        let engine = RecordingEngine()
        engine.isStripHeld = true
        held.engine = engine
        drag(held, over: [2])
        XCTAssertEqual(held.chapterTitle, "b")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(progress.entries["S/a"]?.page, 1, "where the finger took hold")
        held.flush()
        XCTAssertEqual(progress.entries["S/b"]?.page, 5, "the finger still holds it")
        held.engineDidChangeSpread(1, userInitiated: true)
        held.engineDidSettle(on: 1)
        held.close()
        XCTAssertEqual(progress.entries["S/b"]?.ts, 1000)

        let s = try await arrivedWithASaveOnItsWay()
        let arrival = ContinuousClock.now
        s.turn(.next)
        await waitUntil(timeout: 10) { progress.entries["S/b"]?.page == 0 }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - arrival, .milliseconds(500))
        s.close()
    }

    /// The volume gone to is the one being read, also when the last page of
    /// the one before is saved by then and its own page was stored earlier.
    func testTheVolumeTurnedIntoIsTheNewest() async throws {
        let ways: [(String, (ReaderSession) -> Void)] = [
            ("a tap", { $0.turn(.next) }),
            ("a swipe", { [unowned self] in swipe($0, over: 3) }),
            ("a swipe that does not land", { [unowned self] in drag($0, over: [3]) }),
            ("a button", { $0.goToNextChapter() }),
            ("a look first", { for intent in [TapIntent.next, .previous, .next] { $0.turn(intent) } }),
        ]
        for (n, (way, goOn)) in ways.enumerated() {
            let (a, b) = ("S\(n)/a", "S\(n)/b")
            let base = 10_000 * (n + 1)
            progress.mergeRemote(path: b, page: 0, total: 2, ts: base)
            progress.nowMs = { base + 100 }
            let s = await readingVolumes([(a, 3), (b, 2)], from: a)
            s.turn(.next)
            s.turn(.next)
            s.flush()
            XCTAssertEqual(progress.lastRead?.path, a, way)
            goOn(s)
            XCTAssertEqual(s.chapterTitle, "b", way)
            XCTAssertEqual(progress.entries[a]?.ts, base + 100, "\(way): saved before")
            s.close()
            XCTAssertEqual(progress.lastRead?.path, b, way)
            XCTAssertEqual(progress.entries[b]?.page, 0, way)
        }

        // Into b and back: a is read now. A finger that turned back has not
        // turned a page.
        let looks: [(String, isTurn: Bool, (ReaderSession) -> Void)] = [
            ("taps", true, { $0.turn(.next); $0.turn(.previous) }),
            ("one finger", false, { [unowned self] in swipe($0, over: 4, 3) }),
            // The pair on screen now starts a page before the stored one.
            ("the device turned, taps", true, {
                $0.viewportChanged(Self.landscape)
                $0.turn(.next)
                $0.turn(.previous)
            }),
            ("the device turned", false, { $0.viewportChanged(Self.landscape) }),
        ]
        for (n, (way, isTurn, look)) in looks.enumerated() {
            let (a, b) = ("T\(n)/a", "T\(n)/b")
            let base = 100_000 * (n + 1)
            progress.mergeRemote(path: a, page: 3, total: 4, ts: base)
            progress.mergeRemote(path: b, page: 1, total: 2, ts: base + 100)
            progress.nowMs = { base + 200 }
            let s = await readingVolumes([(a, 4), (b, 2)], from: a)
            look(s)
            XCTAssertEqual(s.chapterTitle, "a", way)
            s.flush()
            XCTAssertEqual(progress.lastRead?.path, isTurn ? a : b, way)
            XCTAssertEqual(progress.entries[a]?.page, 3, way)
            s.close()
            XCTAssertEqual(progress.entries[a]?.page, 3, way)
            XCTAssertEqual(progress.entries[a]?.ts, isTurn ? base + 200 : base, way)
            XCTAssertEqual(progress.entries[b]?.ts, base + 100, way)
        }
    }

    /// The volume come back to has news from another device by then: its
    /// page stays, and its time only moves on.
    func testAVolumeComeBackToKeepsItsNews() async throws {
        for (n, isLaterElsewhere) in [false, true].enumerated() {
            let (a, b) = ("S\(n)/a", "S\(n)/b")
            let base = 10_000 * (n + 1)
            progress.nowMs = { base }
            progress.mergeRemote(path: a, page: 3, total: 4, ts: base)
            let s = await readingVolumes([(a, 4), (b, 2)], from: a)
            s.viewportChanged(Self.landscape)
            s.turn(.next)
            s.turn(.previous)
            progress.mergeRemote(path: a, page: 1, total: 4, ts: base + 1000)
            if isLaterElsewhere { progress.mergeRemote(path: b, page: 1, total: 2, ts: base + 2000) }
            progress.nowMs = { base + 3000 }
            s.flush()
            let time = isLaterElsewhere ? base + 3000 : base + 1000
            XCTAssertEqual(progress.lastRead?.path, a)
            XCTAssertEqual(progress.entries[a]?.ts, time)
            XCTAssertEqual(progress.entries[b]?.ts, isLaterElsewhere ? base + 2000 : nil)
            // Once: a page that merely stays open does not get newer.
            progress.mergeRemote(path: b, page: 0, total: 2, ts: base + 4000)
            progress.nowMs = { base + 5000 }
            s.close()
            XCTAssertEqual(progress.lastRead?.path, b)
            XCTAssertEqual(progress.entries[a]?.page, 1)
            XCTAssertEqual(progress.entries[a]?.ts, time)
        }
    }

    // MARK: Every way through three volumes

    /// What a hand or another device does. A new one needs its case here, a
    /// line in `walk` and a place in the rounds.
    private enum Step: String, CaseIterable {
        case next, previous, nextVolume, previousVolume, volumeEnd
        /// One finger for 0.3 s: up to the midpoint and past it to where it
        /// lands, or past it at once and back.
        case swipeOn, swipeBack, pullOn, pullBack
        /// Two spreads, by a second finger that swipes before the first
        /// swipe has landed.
        case flickOn, flickBack
        /// The pages are grouped anew around the one being read. `findStrip`:
        /// the very first page turns out to be a long strip. `learnFacts`: the
        /// server tells which hand each page is for.
        case turnDevice, findStrip, learnFacts, switchDirection
        /// The reader picks the pair that reaches furthest on, or back.
        case pairOn, pairBack
        /// The pages are drawn anew, and nothing else.
        case changePaper
        case wait
        /// Another device reads on in the volume on screen, or in the one that
        /// was there before (the one beside it, when there was none).
        case newsHere, newsThere
    }

    /// What the records must say is told here from what was done, not from
    /// what the session makes of it.
    private struct Walk {
        struct Place: Equatable {
            var volume: String
            var page: Int
        }
        /// Where the reader rests, and the volume on screen before.
        var place: Place
        var before: String
        /// The way the volume was turned into. nil: opened, jumped to, or a
        /// page has been turned in it.
        var cameForward: Bool?
        var lastMoveWasJump = false
        /// Where the book was opened, another device was followed to or the
        /// last save was made. Who is still there has not read on: the record
        /// stays, whatever it says by now, but for the last page of a volume.
        /// If other spreads bring that up, the volume is read.
        var saved: Place
        /// Since then the reader has picked the pair there, or the device was
        /// turned and shows it from its first page on.
        var isRegrouped = false
        /// Since then another device has read on in that volume, and has done
        /// so again after the reader last picked a pair.
        var hasNews = false, hasNewsSinceChoice = false
        /// Opened from the start: the record is given up.
        var startsOver = false
        /// Another volume has been gone to since.
        var hasCrossed = false
        /// When the next save comes.
        var saveAt: TimeInterval?
        /// How deep the reader rests in a long strip; nil at its top. That is
        /// noted as it changes, once the volume has been saved.
        var depth: Double?
    }

    private struct Round {
        var pages: [String: Int]
        var starts: String
        var steps: [Step]
        var length: Int
        var isOnItsSide = false
        /// b starts with a long strip: two steps on the upright screen.
        var hasStrip = false
        /// 「最初から読む」.
        var startsOver = false
        /// Taken before each row.
        var lead: [Step] = []
    }

    /// Three short volumes, one of them a single page, and every row of steps,
    /// 0.3 s each. A volume that was read is left at the page last seen, one
    /// only looked into or passed by keeps its record, the one the reader
    /// stays in or closes is the newest, and news from another device stays
    /// until that volume is read on in here. Neither other spreads nor steps
    /// down a long strip change any of it. How deep a strip was read is noted
    /// for the volumes that are saved, and only for them.
    func testEveryWayThroughThreeVolumes() async throws {
        prefs.haptics = false
        let short = ["a": 2, "b": 1, "c": 3], long = ["a": 2, "b": 3, "c": 1]
        let plain: [Step] = [.next, .previous, .nextVolume, .previousVolume, .swipeOn, .swipeBack,
                             .pullOn, .pullBack, .turnDevice, .wait, .newsHere, .newsThere]
        // Four steps are taken without those that have a like.
        let fewer: [Step] = [.next, .previous, .nextVolume, .pullOn, .pullBack, .turnDevice, .wait, .newsHere]
        let rounds = [
            Round(pages: short, starts: "abc", steps: plain, length: 3),
            Round(pages: long, starts: "abc", steps: plain, length: 3),
            Round(pages: short, starts: "a", steps: fewer, length: 4),
            Round(pages: long, starts: "a", steps: fewer, length: 4),
            Round(pages: short, starts: "ac", steps: [.next, .previous, .nextVolume, .previousVolume, .pullOn,
                                                      .pullBack, .swipeBack, .pairBack, .turnDevice,
                                                      .findStrip, .wait, .newsHere],
                  length: 3, isOnItsSide: true),
            // The strip is known from now on.
            Round(pages: short, starts: "a", steps: [.next, .previous, .pullOn, .pullBack, .findStrip, .turnDevice,
                                                     .wait], length: 4, hasStrip: true),
            Round(pages: long, starts: "ab", steps: fewer + [.findStrip, .changePaper], length: 3,
                  hasStrip: true),
            Round(pages: short, starts: "abc", steps: [.next, .previous, .pullBack, .flickOn, .flickBack, .wait],
                  length: 3, hasStrip: true),
            Round(pages: long, starts: "abc", steps: [.next, .previous, .pullBack, .flickOn, .flickBack, .wait],
                  length: 3, hasStrip: true),
        ]
        let walks = try await take(rounds)
        XCTAssertGreaterThan(walks, 15_000)
    }

    /// The same on a device on its side, where the pages pair up anew while
    /// they are read: that alone saves nothing, and changes nothing about how
    /// a volume is saved when it is left or closed. Only its last page counts,
    /// whatever has brought it up.
    func testEveryWayThroughOtherPairs() async throws {
        prefs.haptics = false
        let pairing: [Step] = [.next, .previous, .nextVolume, .pairOn, .pairBack, .learnFacts,
                               .wait, .newsHere]
        let more: [Step] = pairing + [.volumeEnd, .previousVolume, .pullOn, .turnDevice, .switchDirection]
        // Read on and back: the reader does not follow news any more.
        let reading: [Step] = [.next, .previous, .wait]
        let walks = try await take([
            Round(pages: ["a": 2, "b": 3, "c": 3], starts: "bc", steps: more, length: 3, isOnItsSide: true),
            Round(pages: ["a": 4, "b": 1, "c": 5], starts: "a", steps: more, length: 3, isOnItsSide: true),
            Round(pages: ["a": 4, "b": 3, "c": 1], starts: "ab", steps: pairing, length: 3,
                  isOnItsSide: true, lead: reading),
            Round(pages: ["a": 3, "b": 4, "c": 1], starts: "ab", steps: more, length: 3,
                  isOnItsSide: true, startsOver: true),
            Round(pages: ["a": 3, "b": 3, "c": 1], starts: "ab",
                  steps: [.next, .previous, .flickOn, .flickBack, .pairOn, .pairBack, .learnFacts, .findStrip,
                          .turnDevice, .wait],
                  length: 3, isOnItsSide: true, hasStrip: true, lead: [.next, .previous]),
        ])
        XCTAssertGreaterThan(walks, 9_000)
    }

    /// Walks every row of steps of each round.
    private func take(_ rounds: [Round]) async throws -> Int {
        var walks = 0
        for round in rounds {
            let way = try walkway(for: round)
            for start in round.starts {
                var row = Array(repeating: 0, count: round.length)
                while row[0] < round.steps.count {
                    let idle = await walk(round.lead + row.map { round.steps[$0] }, from: String(start),
                                          on: way).map { $0 - round.lead.count }
                    guard testRun?.failureCount ?? 0 < 20 else { return walks }
                    walks += 1
                    // This volume is too short to be led through.
                    if let idle, idle < 0 { break }
                    // A row that goes on after a step without effect is the
                    // same as a shorter one.
                    var at = idle ?? row.count - 1
                    for later in row.indices where later > at { row[later] = 0 }
                    row[at] += 1
                    while at > 0, row[at] == round.steps.count {
                        row[at] = 0
                        at -= 1
                        row[at] += 1
                    }
                }
            }
        }
        return walks
    }

    private struct Walkway {
        var pages: [String: Int]
        var viewport: CGSize
        var tree: [TreeNode]
        var api: BookqAPI
        /// The records it starts with, as the store keeps them.
        var records: Data
        /// Strips are known, or will be.
        var hasStrips: Bool
        var note: Double?
        var startsOver: Bool
    }

    /// The volume in the middle was read last, in the middle of its strip if
    /// it has one. A single page has no record.
    private func walkway(for round: Round) throws -> Walkway {
        let key = ReadingProgressStore.storageKey(scope: Self.scope)
        UserDefaults.standard.removeObject(forKey: key)
        let progress = ReadingProgressStore(scopeProvider: { Self.scope })
        for (volume, ts) in [("a", 1000), ("c", 2000), ("b", 3000)] where round.pages[volume]! > 1 {
            progress.mergeRemote(path: "S/\(volume)", page: round.hasStrip && volume == "b" ? 0 : 1,
                                 total: round.pages[volume]!, ts: ts)
        }
        let tree = [TreeNode(name: "S", type: "folder", children: ["a", "b", "c"].map { volume in
            // Of an archive no page sizes are asked for.
            TreeNode(name: volume, type: "folder", children: (0..<round.pages[volume]!).map {
                TreeNode(name: "p\($0).jpg", type: "image")
            }, archive: true)
        })]
        let api = StubURLProtocol.api()
        if round.hasStrip {
            pipeline.recordPixelSize(CGSize(width: 400, height: 1000),
                                     for: api.pageURL(folder: "S/b", name: "p0.jpg", original: false),
                                     generation: pipeline.aspectRatioGeneration)
        }
        return Walkway(pages: round.pages, viewport: round.isOnItsSide ? Self.landscape : Self.portrait,
                       tree: tree, api: api,
                       records: try XCTUnwrap(UserDefaults.standard.data(forKey: key)),
                       hasStrips: round.hasStrip || round.steps.contains(.findStrip),
                       note: round.hasStrip ? 0.1 : nil, startsOver: round.startsOver)
    }

    /// Of a volume whose cover stands alone, with a left and a right hand page
    /// by turns after it.
    private static func facts(of volume: ReaderChapter) -> BookFacts {
        BookFacts(path: volume.fullPath, pages: volume.images.enumerated().map { i, page in
            PageFacts(name: page.name, width: 1000, height: 1422,
                      lean: i == 0 ? 0 : i.isMultiple(of: 2) ? -1.5 : 1.5)
        })
    }

    /// Saves whose time has come. What follows is done by the time anybody
    /// else runs.
    private final class Wakes {
        var count = 0
    }

    /// Takes `steps` and says which of them, if any, had no effect.
    private func walk(_ steps: [Step], from start: String, on way: Walkway) async -> Int? {
        UserDefaults.standard.set(way.records, forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        let progress = ReadingProgressStore(scopeProvider: { Self.scope })
        // Every strip is the first page of its volume.
        let strip = "p0.jpg"
        let depths = way.hasStrips ? StripDepthStore(defaults: defaults, scope: Self.scope) : nil
        for volume in way.pages.keys { depths?.forget(leaf: "S/\(volume)") }
        if let note = way.note { depths?.keep(note, leaf: "S/b", page: strip) }
        prefs.applyDirection(.rightToLeft)
        let notesScope = "\(Self.scope).walk"
        UserDefaults.standard.removeObject(forKey: ReaderNotesStore.storageKey(scope: notesScope))
        let clock = ManualClock(), wakes = Wakes()
        progress.nowMs = { 1_000_000 + Int((clock.now * 1000).rounded()) }
        let began = ContinuousClock.now
        let s = ReaderSession(
            path: "S/\(start)",
            deps: .init(api: way.api, tree: way.tree, progress: progress, offline: offline,
                        originalImages: false, external: nil, pipeline: pipeline,
                        stripDepths: depths, notes: ReaderNotesStore(scopeProvider: { notesScope }),
                        now: { began + .seconds(clock.now) },
                        sleep: { _ in
                            try await clock.sleep(0.5)
                            wakes.count += 1
                        }),
            prefs: prefs, startFromBeginning: way.startsOver)
        await s.load(viewport: way.viewport)
        defer { s.close() }

        typealias Records = [String: (entry: ReadingProgressStore.Entry?, depth: Double?)]
        func record(_ volume: String) -> ReadingProgressStore.Entry? { progress.entries["S/\(volume)"] }
        // In c none is ever found.
        func note(_ volume: String) -> Double? {
            volume == "c" ? nil : depths?.depth(leaf: "S/\(volume)", page: strip)
        }
        func records() -> Records {
            var found: Records = [:]
            for volume in way.pages.keys { found[volume] = (record(volume), note(volume)) }
            return found
        }
        func here() -> Walk.Place { .init(volume: s.chapterTitle ?? "", page: s.currentIdx) }
        func depth() -> Double? { s.strips.depth.flatMap { $0 > 0 ? $0 : nil } }
        var walk = Walk(place: here(), before: start == "b" ? "a" : "b", saved: here(),
                        startsOver: way.startsOver, depth: depth())
        var told = steps[..<0]

        func fail(_ what: String) {
            let now = records().sorted { $0.key < $1.key }.map { volume, kept in
                "\(volume) p\(kept.entry?.page ?? -1) \(kept.entry?.ts ?? 0) \(kept.depth ?? 0)"
            }
            XCTFail("\(what): from \(start) of \(way.pages["b"]!) in b, \(told.map(\.rawValue)), \(now) at \(progress.nowMs())")
        }
        /// Since `old` nothing but the records of `volumes` has changed.
        func check(_ old: Records, onlyIn volumes: Set<String> = []) {
            for volume in way.pages.keys where !volumes.contains(volume) {
                let (was, now) = (old[volume]?.entry, record(volume))
                let isHere = volume == walk.place.volume
                // The one on screen may get its title at any time.
                let isSame = isHere ? was?.page == now?.page && was?.ts == now?.ts : was == now
                if !isSame { fail("\(volume) was not read") }
                let depth = isHere && !walk.hasCrossed ? walk.depth : old[volume]?.depth
                if note(volume) != depth { fail("another depth is noted for \(volume)") }
            }
        }
        /// The volume the reader rests in, whose pages are in the spreads of
        /// `work`, has been saved since `old`.
        func checkSaved(since old: Records, in work: ReaderWork? = nil) {
            var isRecorded = true
            defer {
                if isRecorded {
                    walk.saved = walk.place
                    (walk.isRegrouped, walk.startsOver) = (false, false)
                    (walk.hasNews, walk.hasNewsSinceChoice) = (false, false)
                }
                walk.hasCrossed = false
                walk.saveAt = nil
            }
            let volume = walk.place.volume
            check(old, onlyIn: [volume])
            guard let work = work ?? s.work, let now = record(volume) else { return fail("\(volume) is not saved") }
            func chapter(_ page: Int) -> Int { work.chapterInfo(at: page).chapterIdx }
            let page = work.chapterInfo(at: walk.place.page).localIdx
            let was = old[volume]?.entry
            let seen = work.spreads[work.spreadOf(walk.place.page)]
            if seen.contains(where: { chapter($0) != chapter(walk.place.page) }) { fail("two volumes face each other") }
            let isRead = work.chapterInfo(at: seen.last!).localIdx == way.pages[volume]! - 1
            var stays = walk.place == walk.saved && was != nil
            if stays, walk.startsOver, !walk.hasNews { stays = false }
            if stays, walk.isRegrouped, !walk.hasNewsSinceChoice, isRead, was?.isFinished == false { stays = false }
            if now.page != (stays ? was?.page : page) { fail("\(volume) is not saved where it was read") }
            if note(volume) != walk.depth { fail("\(volume) is not noted as deep as it was read") }
            isRecorded = !stays || !walk.hasNews && !walk.isRegrouped
            if isRead, isRecorded, !now.isFinished { fail("\(volume) is not finished") }
            // In a volume, coming back to the very page that is stored does
            // not make it newer.
            if walk.hasCrossed || !stays && was?.page != page {
                if progress.lastRead?.path != "S/\(volume)" { fail("\(volume) is not the newest") }
            } else if now.ts != was?.ts {
                fail("\(volume) has become newer")
            }
        }
        func scheduleSave() {
            if walk.saveAt == nil { walk.saveAt = clock.now + 0.5 }
        }
        /// The reader may have come to rest elsewhere since `old`. The depth in
        /// the volume being read is noted once the strip `hasLanded`.
        func rested(since old: Records, isJump: Bool = false, hasLanded: Bool = true) {
            let place = here(), left = walk.place
            defer { walk.depth = depth() }
            guard place != left else {
                walk.depth = depth()
                return check(old)
            }
            if place.volume == left.volume {
                walk.depth = depth()
                if hasLanded { check(old) }
                walk.cameForward = nil
            } else {
                let isForward = place.page > left.page
                // Who has stayed until it was saved has not only looked in.
                let hasStayed = !walk.hasCrossed && left == walk.saved
                if !hasStayed, walk.cameForward == !isForward || isJump && walk.lastMoveWasJump {
                    check(old)
                } else {
                    checkSaved(since: old)
                }
                walk.hasCrossed = true
                walk.before = left.volume
                walk.cameForward = isJump ? nil : isForward
                walk.saveAt = nil
            }
            walk.lastMoveWasJump = isJump
            walk.place = place
            scheduleSave()
        }
        /// Lets others run until `isSo`. How far they get in one yield is up
        /// to the machine.
        func yield(until isSo: () -> Bool) async {
            for _ in 1...1000 {
                if isSo() { return }
                await Task.yield()
            }
        }
        /// 0.3 s go by. A save comes due 0.2 s into them, between two steps.
        func pass() async {
            for _ in 1...2 { await Task.yield() }
            await yield { walk.saveAt == nil || clock.sleeping > 0 }
            let old = records(), saves = wakes.count + clock.sleeping
            clock.advance(by: 0.25)
            let isDue = walk.saveAt.map { $0 <= clock.now } ?? false
            await yield { wakes.count + clock.sleeping >= saves }
            clock.advance(by: 0.05)
            if isDue { checkSaved(since: old) } else { check(old) }
        }
        /// One finger takes the strip a spread on or back. False: it cannot.
        func finger(on isForward: Bool, lands: Bool) async -> Bool {
            let old = records()
            let from = s.currentSpread, to = isForward ? from + 1 : from - 1
            guard !s.endReached, s.work?.spreads.indices.contains(to) == true else { return false }
            s.engineWillBeginDragging()
            // The time of a look does not run on the way back out of it, nor
            // while the finger may yet go there.
            if walk.cameForward != nil, lands { walk.saveAt = nil }
            if lands { await pass() }
            s.engineDidChangeSpread(to, userInitiated: true)
            if !lands {
                check(old)
                if here().volume != walk.place.volume, walk.cameForward == !isForward { walk.saveAt = nil }
                await pass()
                s.engineDidChangeSpread(from, userInitiated: true)
                if here() != walk.place { fail("the finger has moved the reader") }
                if walk.cameForward != nil { walk.saveAt = nil }
            }
            let then = records()
            s.engineDidSettle(on: s.currentSpread)
            rested(since: then)
            scheduleSave()
            return true
        }
        /// Two fingers, one after the other, take the strip two spreads on or
        /// back. False: it is not that long.
        func flick(on isForward: Bool) -> Bool {
            let old = records()
            let from = s.currentSpread, spreads = isForward ? [from + 1, from + 2] : [from - 1, from - 2]
            guard !s.endReached, s.work?.spreads.indices.contains(spreads[1]) == true else { return false }
            drag(s, over: [spreads[0]])
            s.engineWillBeginDragging()
            rested(since: old, hasLanded: false)
            let then = records()
            s.engineDidChangeSpread(spreads[1], userInitiated: true)
            s.engineDidSettle(on: spreads[1])
            rested(since: then)
            scheduleSave()
            return true
        }
        /// The same pages in other spreads. False: they were not changed. The
        /// page being read stays, unless the reader sees two at a time from
        /// now on, or no more (`isTurning`), or has picked them: then it is
        /// the first of them.
        func regroup(isTurning: Bool = false, choosing choice: ReaderSession.PairChoice? = nil,
                     _ change: () async -> Void) async -> Bool {
            let old = records()
            let work = s.work
            await change()
            guard s.work?.spreads != work?.spreads || s.work?.longStrips != work?.longStrips else {
                if here() != walk.place { fail("the same spreads led to another page") }
                check(old)
                return false
            }
            walk.depth = depth()
            // Whoever picks a pair has stayed on the page they turned to.
            if choice != nil, walk.saveAt != nil { checkSaved(since: old, in: work) } else { check(old) }
            var place = walk.place
            if isTurning, let pairs = s.work?.pageMode == .spread ? s.work : work {
                place.page = pairs.spreads[pairs.spreadOf(place.page)][0]
            }
            if let first = choice?.pages.first { place.page = first }
            if here() != place { fail("other spreads led to another page") }
            if walk.saved == walk.place {
                if choice != nil || place != walk.place { walk.isRegrouped = true }
                if choice != nil { walk.hasNewsSinceChoice = false }
                walk.saved = place
            }
            walk.place = place
            return true
        }

        for (n, step) in steps.enumerated() {
            told = steps[...n]
            let old = records()
            switch step {
            case .next, .previous, .nextVolume, .previousVolume, .volumeEnd:
                let hadEnded = s.endReached, depth = s.strips.depth
                switch step {
                case .next: s.turn(.next)
                case .previous: s.turn(.previous)
                case .nextVolume: s.goToNextChapter()
                case .volumeEnd: s.goToChapterEnd()
                default: s.goToPreviousChapter()
                }
                if here() == walk.place, s.endReached == hadEnded, !s.wantsToClose,
                   s.strips.depth == depth { return n }
                rested(since: old, isJump: [.nextVolume, .previousVolume, .volumeEnd].contains(step))
                if s.endReached, !hadEnded { scheduleSave() }
            case .swipeOn, .pullOn:
                guard await finger(on: true, lands: step == .swipeOn) else { return n }
            case .swipeBack, .pullBack:
                guard await finger(on: false, lands: step == .swipeBack) else { return n }
            case .flickOn, .flickBack:
                guard flick(on: step == .flickOn) else { return n }
            case .turnDevice:
                let isUpright = s.viewport == Self.portrait
                guard await regroup(isTurning: true, {
                    s.viewportChanged(isUpright ? Self.landscape : Self.portrait)
                }) else { return n }
                scheduleSave()
            case .pairOn, .pairBack:
                let choices = s.pairChoices.filter { !$0.isCurrent }
                func reach(_ choice: ReaderSession.PairChoice) -> Int {
                    step == .pairOn ? choice.pages.last! : -choice.pages[0]
                }
                guard let choice = choices.max(by: { reach($0) < reach($1) }),
                      await regroup(choosing: choice, { s.choosePair(choice) }) else { return n }
                if s.pairChoices.first?.pages != choice.pages { fail("another pair came up") }
            case .learnFacts:
                guard !steps[..<n].contains(.learnFacts) else { return n }
                _ = await regroup {
                    guard let work = s.work else { return }
                    for (c, volume) in work.chapters.enumerated() {
                        s.evidence.learn(from: Self.facts(of: volume), chapter: c, of: work)
                    }
                    s.regroup()
                }
            case .switchDirection:
                _ = await regroup {
                    s.setDirection(prefs.direction == .rightToLeft ? .leftToRight : .rightToLeft)
                }
            case .findStrip:
                guard await regroup({
                    s.pageDidLoad(0, aspectRatio: 0.3)
                    for _ in 1...3 { await Task.yield() }
                }) else { return n }
                if s.work?.longStrips.contains(0) != true { fail("no strip was found") }
            case .changePaper:
                s.setPaper(s.tone == .night ? .white : .night)
                check(old)
                if here() != walk.place { fail("another paper led to another page") }
            case .wait:
                guard n > 0, steps[n - 1] != .wait else { return n }
            case .newsHere, .newsThere:
                let volume = step == .newsHere ? walk.place.volume : walk.before
                let page = ((old[volume]?.entry?.page ?? -1) + 1) % way.pages[volume]!
                progress.mergeRemote(path: "S/\(volume)", page: page, total: way.pages[volume]!,
                                     ts: progress.nowMs())
                check(old, onlyIn: [volume])
                if volume == walk.saved.volume { (walk.hasNews, walk.hasNewsSinceChoice) = (true, true) }
                let place = here()
                if place != walk.place {
                    // The reader followed it by itself, and has read nothing.
                    if place.volume != walk.place.volume {
                        (walk.before, walk.saveAt) = (walk.place.volume, nil)
                    }
                    (walk.place, walk.saved) = (place, place)
                    (walk.isRegrouped, walk.startsOver) = (false, false)
                    (walk.hasNews, walk.hasNewsSinceChoice) = (false, false)
                    (walk.cameForward, walk.hasCrossed, walk.lastMoveWasJump) = (nil, false, true)
                    walk.depth = depth()
                    scheduleSave()
                }
            }
            if s.wantsToClose { break }
            await pass()
        }
        let old = records()
        s.close()
        checkSaved(since: old)
        return nil
    }

    /// The reader goes by itself where another device went on: nobody has
    /// read the volume it had opened.
    func testAVolumeLeftForNewsIsNotRead() async throws {
        let s = await readingVolumes([("S/a", 1), ("S/b", 9)], from: "S/a")
        progress.mergeRemote(path: "S/b", page: 5, total: 9, ts: 1000)
        XCTAssertEqual(s.chapterTitle, "b")
        s.close()
        XCTAssertNil(progress.entries["S/a"])
        XCTAssertEqual(progress.entries["S/b"]?.page, 5)
        XCTAssertEqual(progress.entries["S/b"]?.ts, 1000)
    }

    /// What the library holds while a book is open.
    private var shelf: [TreeNode] = []

    /// The shelf gets more volumes while the book is open.
    func testVolumesThatCameMeanwhileAreReadOnInto() async {
        for viewport in [Self.portrait, Self.landscape] {
            func library(_ volumes: [(name: String, pages: Int)]) -> [TreeNode] {
                [TreeNode(name: "S", type: "folder",
                          children: volumes.map { Self.leaf($0.name, pages: $0.pages) })]
            }
            shelf = library([("a", 3)])
            let engine = RecordingEngine()
            let s = ReaderSession(
                path: "S/a",
                deps: .init(api: StubURLProtocol.api(), tree: shelf, progress: progress,
                            offline: offline, originalImages: false, external: nil,
                            pipeline: pipeline,
                            readingOrder: { [unowned self] in
                                ReadingOrder(for: $0, in: shelf, isBroken: { $0 == "S/b" },
                                             isVisible: { $0 != "S/d" })
                            }),
                prefs: prefs)
            s.engine = engine
            await s.load(viewport: viewport)
            while s.work?.isLastSpread(s.currentSpread) == false { s.turn(.next) }
            let (index, spread, pages) = (s.currentIdx, s.currentSpread, s.work?.spreads)
            XCTAssertEqual(s.counterText, "3 / 3")

            shelf = library([("0", 1), ("a", 3), ("b", 0), ("c", 2), ("d", 2)])
            engine.reloads = []
            s.turn(.next)
            XCTAssertFalse(s.endReached)
            XCTAssertEqual(s.chapterBanner, "c（bは開けません）")
            XCTAssertEqual(s.counterText, "1 / 2")
            XCTAssertEqual(engine.reloads, [spread], "drawn anew where it was")
            XCTAssertEqual(engine.scrolls.last, .init(spread: spread + 1, animated: true))
            XCTAssertEqual(s.work.map { Array($0.spreads.prefix(spread + 1)) }, pages)
            s.turn(.previous)
            XCTAssertEqual(s.currentIdx, index)
            XCTAssertEqual(s.currentSpread, spread)
            XCTAssertEqual(s.counterText, "3 / 3")

            while s.work?.isLastSpread(s.currentSpread) == false { s.turn(.next) }
            s.turn(.next)
            XCTAssertEqual(s.ending?.title, "cまで読みました")
            XCTAssertEqual(s.work?.chapters.map(\.name), ["a", "c"])
            s.close()
        }
    }

    func testABrokenVolumeIsPassedOverAndNamed() async {
        let s = await readingVolumes([("S/第1巻", 2), ("S/第2巻", 0), ("S/第3巻", 2)], from: "S/第1巻",
                                     isBroken: { $0 == "S/第2巻" })
        s.turn(.next)
        s.turn(.next)
        XCTAssertEqual(s.chapterTitle, "第3巻")
        XCTAssertEqual(s.counterText, "1 / 2")
        XCTAssertEqual(s.chapterBanner, "第3巻（第2巻は開けません）")
        s.turn(.previous)
        XCTAssertEqual(s.chapterTitle, "第1巻")
        XCTAssertEqual(s.counterText, "2 / 2")
        XCTAssertEqual(s.chapterBanner, "第1巻（第2巻は開けません）")
        s.goToNextChapter()
        XCTAssertEqual(s.counterText, "1 / 2")
        XCTAssertEqual(s.chapterBanner, "第3巻")
    }

    /// At launch the book opens before the server has been asked.
    func testAVolumeFoundBrokenWhileReadingIsNamed() async {
        var broken: Set<String> = []
        let s = await readingVolumes([("S/a", 1), ("S/b", 0), ("S/c", 1), ("S/d", 0)], from: "S/a",
                                     isBroken: { broken.contains($0) })
        s.turn(.next)
        XCTAssertEqual(s.chapterBanner, "c", "not known to be broken")
        s.turn(.previous)
        broken = ["S/b", "S/d"]
        s.turn(.next)
        XCTAssertEqual(s.chapterBanner, "c（bは開けません）")
        s.turn(.next)
        XCTAssertEqual(s.ending?.note, "dはファイルが壊れていて開けません")
    }

    func testBannerStaysLongerWhenAVolumeWasSkipped() async {
        XCTAssertEqual(ReaderSession.bannerDuration(skipping: 0), .milliseconds(1500))
        XCTAssertEqual(ReaderSession.bannerDuration(skipping: 1), .seconds(4))
        XCTAssertEqual(ReaderSession.bannerDuration(skipping: 3), .seconds(4))

        let s = await readingVolumes([("S/a", 1), ("S/b", 0), ("S/c", 1)], from: "S/a",
                                     isBroken: { $0 == "S/b" })
        s.turn(.next)
        try? await Task.sleep(for: .milliseconds(2500))
        XCTAssertEqual(s.chapterBanner, "c（bは開けません）", "gone as soon as a plain name")
        await waitUntil(timeout: 6) { s.chapterBanner == nil }
    }

    func testTheEndFaceLeavesThePositionAlone() async throws {
        let s = await loaded("Other")
        for _ in 0..<3 { s.turn(.next) }
        s.flush()
        let saved = try XCTUnwrap(progress.entries["Other"])
        XCTAssertEqual(saved.page, 3)
        progress.nowMs = { saved.ts + 60_000 }

        s.turn(.next)
        XCTAssertTrue(s.endReached)
        XCTAssertEqual(s.ending?.title, "Otherを読み終えました")
        XCTAssertEqual(s.currentIdx, 3)
        XCTAssertEqual(s.counterText, "4 / 4")
        s.flush()
        XCTAssertEqual(progress.entries["Other"], saved)

        s.turn(.previous)
        XCTAssertFalse(s.endReached)
        XCTAssertEqual(s.currentIdx, 3)
        s.flush()
        XCTAssertEqual(progress.entries["Other"], saved)
        s.turn(.previous)
        XCTAssertEqual(s.currentIdx, 2)
    }

    func testTheEndFaceClosesOnlyAfterAPause() async {
        let start = ContinuousClock.now
        var time = Duration.zero
        /// The last volume of a book with its end face up since 0.
        func atTheEnd() async -> ReaderSession {
            time = .zero
            let s = await readingVolumes([("S/a", 1), ("S/b", 1)], from: "S/b", now: { start + time })
            s.turn(.next)
            XCTAssertTrue(s.endReached)
            XCTAssertFalse(s.wantsToClose)
            return s
        }
        func turnOn(_ s: ReaderSession, at ms: Int) {
            time = .milliseconds(ms)
            s.turn(.next)
        }
        let s = await atTheEnd()
        turnOn(s, at: 300)
        XCTAssertFalse(s.wantsToClose)
        turnOn(s, at: 700)
        XCTAssertFalse(s.wantsToClose, "0.4 s after the last one")
        XCTAssertTrue(s.endReached)
        turnOn(s, at: 1300)
        XCTAssertTrue(s.wantsToClose)

        let early = await atTheEnd()
        turnOn(early, at: 499)
        XCTAssertFalse(early.wantsToClose)
        let onTime = await atTheEnd()
        turnOn(onTime, at: 500)
        XCTAssertTrue(onTime.wantsToClose)

        // Back and forth, the pause counts from when the face came up again.
        let again = await atTheEnd()
        time = .milliseconds(600)
        again.turn(.previous)
        turnOn(again, at: 900)
        XCTAssertTrue(again.endReached)
        turnOn(again, at: 1200)
        XCTAssertFalse(again.wantsToClose)
    }

    /// The end face is up in place of the page: nothing is left on the
    /// screen that speaks of one, and what moves the reader takes it away.
    func testTheEndFaceMakesRoomForNothingElse() async throws {
        let s = await readingVolumes([("S/a", 2), ("S/b", 1)], from: "S/a")
        s.turn(.next)
        s.turn(.next)
        XCTAssertEqual(s.chapterBanner, "b")
        s.toggleChrome()
        s.turn(.next)
        XCTAssertTrue(s.endReached)
        XCTAssertNil(s.chapterBanner)
        XCTAssertFalse(s.chromeVisible, "as after any turn")
        s.turn(.toggleChrome)
        XCTAssertTrue(s.chromeVisible)
        XCTAssertTrue(s.endReached)
        s.goToPreviousChapter()
        XCTAssertFalse(s.endReached)
        XCTAssertEqual(s.counterText, "1 / 2")
        XCTAssertEqual(s.chapterTitle, "a")
    }

    /// Two pages side by side, then one at a time: the last spread is the
    /// last page now.
    func testBackFromTheEndFaceAfterARotation() async {
        let s = await loaded("Other", viewport: Self.landscape)
        s.turn(.next)
        s.turn(.next)
        XCTAssertTrue(s.endReached)
        XCTAssertEqual(s.currentIdx, 2)
        s.viewportChanged(Self.portrait)
        XCTAssertTrue(s.endReached)
        s.turn(.previous)
        XCTAssertFalse(s.endReached)
        XCTAssertEqual(s.counterText, "4 / 4")
    }

    /// Opened at its last page and turned on once: that is a turn, so the
    /// reader does not go anywhere by itself any more.
    func testNewsAtTheEndFaceIsOnlyOffered() async throws {
        progress.mergeRemote(path: "Long", page: 9, total: 10, ts: 1000)
        let s = try await reading("Long", hop: ReaderHop(path: "Long", back: .init(path: "Other", page: 1)))
        XCTAssertEqual(s.currentIdx, 9)
        XCTAssertNotNil(s.wayBack)
        s.turn(.next)
        XCTAssertTrue(s.endReached)
        XCTAssertNil(s.wayBack, "read on from here")
        progress.mergeRemote(path: "Long", page: 4, total: 10, ts: 2000)
        XCTAssertTrue(s.endReached)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Long 5ページへ")
        s.followElsewhere()
        XCTAssertFalse(s.endReached)
        XCTAssertEqual(s.currentIdx, 4)
        XCTAssertEqual(s.wayBack?.text, "Long 10ページへ戻る")
    }

    /// The offered page was turned to meanwhile, and on past it.
    func testAnOfferForThePageUnderTheEndFaceShowsIt() async throws {
        let s = try await reading("Long", fromStart: true)
        progress.mergeRemote(path: "Long", page: 9, total: 10, ts: 2000)
        XCTAssertNotNil(s.elsewhere)
        s.scrub(to: 9)
        s.turn(.next)
        XCTAssertTrue(s.endReached)
        XCTAssertNotNil(s.elsewhere)
        s.followElsewhere()
        XCTAssertFalse(s.endReached)
        XCTAssertEqual(s.currentIdx, 9)
        XCTAssertNil(s.elsewhere)
    }

    func testCrossingIntoNextChapterShowsBanner() async {
        let s = await loaded("Lib/Series/ch1")
        XCTAssertNil(s.chapterBanner)
        s.turn(.next)
        s.turn(.next)
        XCTAssertNil(s.chapterBanner, "turns inside a chapter show no banner")
        s.turn(.next)
        XCTAssertEqual(s.chapterBanner, "ch2")
        XCTAssertEqual(s.chapterTitle, "ch2")
        XCTAssertEqual(s.counterText, "1 / 2")
        XCTAssertTrue(s.hasPreviousChapter)
        XCTAssertFalse(s.hasNextChapter)
        await waitUntil(timeout: 4) { s.chapterBanner == nil }
    }

    /// The button that opens a drawer closes it, and a chrome that comes
    /// back does so without one.
    func testADrawerClosesWithItsButtonAndWithTheChrome() async {
        let s = await loaded("Other")
        XCTAssertNil(s.openDrawer)
        s.toggleDrawer(.light)
        XCTAssertEqual(s.openDrawer, .light)
        s.toggleDrawer(.light)
        XCTAssertNil(s.openDrawer)

        s.toggleDrawer(.light)
        s.toggleChrome()
        s.toggleChrome()
        XCTAssertTrue(s.chromeVisible)
        XCTAssertNil(s.openDrawer)
    }

    func testScrubAndChapterJumpsKeepChrome() async {
        let s = await loaded("Lib/Series/ch1")
        XCTAssertEqual(s.sliderMax, 2)
        XCTAssertEqual(s.pageIndex(forSliderValue: 1), 1)
        s.scrub(to: 2)
        XCTAssertEqual(s.counterText, "3 / 3")
        XCTAssertEqual(s.sliderValue, 2)
        XCTAssertTrue(s.chromeVisible, "jumps from the chrome keep it open")
        s.goToNextChapter()
        XCTAssertEqual(s.chapterTitle, "ch2")
        XCTAssertEqual(s.sliderMax, 1)
        XCTAssertEqual(s.chapterLocalPageNumber(ofPage: s.currentIdx), 1)
        s.goToPreviousChapter()
        XCTAssertEqual(s.currentIdx, 0)
        XCTAssertEqual(s.chapterTitle, "ch1")
    }

    func testChapterStartAndEndKeys() async {
        let s = await loaded("Lib/Series/ch1")
        s.goToChapterEnd()
        XCTAssertEqual(s.counterText, "3 / 3")
        s.goToChapterStart()
        XCTAssertEqual(s.counterText, "1 / 3")
        XCTAssertFalse(s.chromeVisible, "keys are page turns")
    }

    // MARK: - Engine callbacks

    func testUserSwipeReportsHideChromeAndSettleSaves() async {
        let engine = RecordingEngine()
        let s = await loaded("Other", engine: engine)
        s.engineDidChangeSpread(2, userInitiated: true)
        XCTAssertEqual(s.currentIdx, 2)
        XCTAssertFalse(s.chromeVisible)
        XCTAssertNil(progress.entries["Other"], "nothing is saved mid-swipe")
        s.engineDidSettle(on: 2)
        await waitUntil(timeout: 3) { self.progress.entries["Other"]?.page == 2 }
    }

    /// The resume point follows the counter: an animated turn saves its
    /// target without waiting for the strip to settle (web snapTo parity),
    /// so a process ended before the settle does not resume a page back.
    func testAnAnimatedTurnSavesItsTargetBeforeTheSettle() async {
        let engine = RecordingEngine()
        let s = await loaded("Other", engine: engine)
        s.turn(.next)
        XCTAssertEqual(engine.scrolls.last, .init(spread: 1, animated: true))
        XCTAssertEqual(s.counterText, "2 / 4")
        // The recording engine never reports a landing.
        await waitUntil(timeout: 3) { self.progress.entries["Other"]?.page == 1 }
    }

    /// A turn that reaches a closed reader (a key during the dismissal)
    /// saves nothing after the close's final save.
    func testATurnAfterCloseSavesNothing() async {
        let s = await loaded("Other", engine: RecordingEngine())
        s.close()
        let saved = progress.entries["Other"]
        s.turn(.next)
        try? await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(progress.entries["Other"]?.page, saved?.page)
    }

    /// Nor does the scene going inactive before the closed reader leaves
    /// the screen: its flush saves nothing after the close.
    func testAFlushAfterCloseSavesNothing() async {
        let s = await loaded("Other", engine: RecordingEngine())
        s.close()
        let saved = progress.entries["Other"]
        s.turn(.next)
        s.flush()
        XCTAssertEqual(progress.entries["Other"]?.page, saved?.page)
    }

    /// A burst of turns saves during the burst: the save armed by its first
    /// turn is not pushed back by the next ones.
    /// Animated turns that never land (the recording engine reports no
    /// settle), as in a burst: the turns' own saves land during it, each
    /// with the page the counter showed when it fired.
    /// The burst goes back and forth so it never reaches the book's end
    /// and never pauses: it lasts until the save lands (or 10 s pass), so
    /// a slow host only makes it longer. A save re-armed by every turn
    /// never fires while the burst goes on.
    func testABurstOfTurnsSavesWhileItGoesOn() async {
        let s = await loaded("Long", engine: RecordingEngine())
        let deadline = Date().addingTimeInterval(10)
        var turns = 0
        XCTAssertNil(progress.entries["Long"], "opening saves nothing by itself")
        while progress.entries["Long"] == nil, Date() < deadline {
            s.turn(turns % 2 == 0 ? .next : .previous)
            turns += 1
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNotNil(progress.entries["Long"], "saved during the burst, not only after it")
        if let saved = progress.entries["Long"]?.page {
            XCTAssertTrue([0, 1].contains(saved), "saved \(saved), a page the burst showed")
        }
        s.close()
    }

    // MARK: - Prefetch heading

    func testPrefetchLeansTheWayTheReaderTurns() async {
        progress.record(path: "Long", page: 5, total: 10)
        let s = await loaded("Long")
        XCTAssertEqual(s.prefetchHeading, .forward, "a book opens reading forward")
        XCTAssertEqual(s.prefetchPages, [5, 6, 4, 7, 3, 8, 9])
        s.turn(.previous)
        XCTAssertEqual(s.currentSpread, 4)
        XCTAssertEqual(s.prefetchHeading, .backward)
        XCTAssertEqual(s.prefetchPages, [4, 3, 5, 2, 6, 1, 0],
                       "paging back warms four spreads behind, two ahead")
        s.turn(.next)
        XCTAssertEqual(s.prefetchHeading, .forward)
        XCTAssertEqual(s.prefetchPages, [5, 6, 4, 7, 3, 8, 9])
    }

    func testTurnAtTheFirstPageKeepsTheHeading() async {
        let s = await loaded("Long")
        XCTAssertEqual(s.currentSpread, 0)
        s.turn(.previous)
        XCTAssertEqual(s.prefetchHeading, .forward, "a turn that does not move is no heading")
    }

    func testSwipesPointTheHeadingTheWayTheyWent() async {
        let engine = RecordingEngine()
        progress.record(path: "Long", page: 5, total: 10)
        let s = await loaded("Long", engine: engine)
        s.engineDidChangeSpread(4, userInitiated: true)
        XCTAssertEqual(s.prefetchHeading, .backward)
        s.engineDidSettle(on: 4)
        XCTAssertEqual(s.prefetchHeading, .backward, "settling where it already is changes nothing")
        XCTAssertEqual(s.prefetchPages.first, 4)
        s.engineDidSettle(on: 5)
        XCTAssertEqual(s.prefetchHeading, .forward)
    }

    func testJumpsReadOnForward() async {
        progress.record(path: "Long", page: 5, total: 10)
        let s = await loaded("Long")
        s.turn(.previous)
        XCTAssertEqual(s.prefetchHeading, .backward)
        // Overview / scrubber land on a page to read on from.
        s.goTo(page: 2, animated: false)
        XCTAssertEqual(s.prefetchHeading, .forward)
        XCTAssertEqual(s.prefetchPages, [2, 3, 1, 4, 0, 5, 6])
        s.turn(.previous)
        XCTAssertEqual(s.prefetchHeading, .backward)
        s.goToChapterStart()
        XCTAssertEqual(s.prefetchHeading, .forward)
    }

    func testPageDidLoadRecordsAspectRatioAndRelayoutsOnce() async {
        let engine = RecordingEngine()
        let s = await loaded("Other", engine: engine)
        XCTAssertEqual(s.aspectRatio(ofPage: 1), ReaderSession.defaultAspectRatio)
        s.pageDidLoad(1, aspectRatio: 1.4)
        XCTAssertEqual(s.aspectRatio(ofPage: 1), 1.4)
        XCTAssertEqual(s.aspectRatio(ofPage: 2), 1.4, "unmeasured pages follow lastAR")
        XCTAssertEqual(engine.geometryChanges, 1)
        s.pageDidLoad(1, aspectRatio: 1.4)
        XCTAssertEqual(engine.geometryChanges, 1, "an unchanged ratio does not relayout")
    }

    // MARK: - Saving

    func testMultiChapterSavesChapterLeafAndLocalPage() async {
        let s = await loaded("Lib/Series/ch1")
        for _ in 0..<3 { s.turn(.next) }
        s.flush()
        XCTAssertEqual(progress.entries["Lib/Series/ch2"]?.page, 0)
        XCTAssertEqual(progress.entries["Lib/Series/ch2"]?.total, 2)
        XCTAssertEqual(progress.entries["Lib/Series/ch2"]?.title, "ch2")
        XCTAssertNil(progress.entries["Lib/Series"])
        s.turn(.next)
        s.flush()
        XCTAssertEqual(progress.entries["Lib/Series/ch2"]?.page, 1)
    }

    func testSingleChapterSavesOpenedPathAndIndex() async {
        let s = await loaded("Other")
        s.turn(.next)
        s.turn(.next)
        s.flush()
        XCTAssertEqual(progress.entries["Other"]?.page, 2)
        XCTAssertEqual(progress.entries["Other"]?.total, 4)
        XCTAssertEqual(progress.entries["Other"]?.title, "Other")
    }

    func testSaveIsDebouncedAfterLanding() async {
        let s = await loaded("Other")
        s.turn(.next)
        XCTAssertNil(progress.entries["Other"])
        await waitUntil(timeout: 3) { self.progress.entries["Other"]?.page == 1 }
    }

    /// Review DC_kwDOU81-HM4BOHJA: the final two-page spread saves its first
    /// page (the resume page) and records the spread's last page, so the
    /// book counts as read to the end without a `+2` guess.
    func testFinalSpreadSavesFirstPageAndCountsAsFinished() async throws {
        let s = await loaded("Other", viewport: Self.landscape)
        XCTAssertEqual(s.work?.spreads, [[0, 1], [2, 3]])
        s.turn(.next)
        s.flush()
        let e = try XCTUnwrap(progress.entries["Other"])
        XCTAssertEqual(e.page, 2, "the resume page stays the spread's first page")
        XCTAssertEqual(e.lastVisible, 3)
        XCTAssertTrue(e.isFinished)
    }

    func testSinglePageOneShortOfTheEndIsNotFinished() async throws {
        let s = await loaded("Other")
        s.goTo(page: 2, animated: false)
        s.flush()
        let e = try XCTUnwrap(progress.entries["Other"])
        XCTAssertEqual(e.lastVisible, 2)
        XCTAssertFalse(e.isFinished, "one page is still left")
    }

    /// A multi-chapter work records the chapter's own leaf with a
    /// chapter-local last visible page.
    func testMultiChapterSavesChapterLocalLastVisible() async throws {
        let s = await loaded("Lib/Series/ch1", viewport: Self.landscape)
        s.goTo(page: 2, animated: false)
        s.flush()
        let e = try XCTUnwrap(progress.entries["Lib/Series/ch1"])
        XCTAssertEqual(e.total, 3)
        XCTAssertEqual(e.lastVisible, 2)
        XCTAssertTrue(e.isFinished)
    }

    func testCloseSavesAndEndsExternalPresentation() async {
        let external = ExternalDisplayStore()
        let s = await loaded("Other", external: external)
        XCTAssertNotNil(external.presentation)
        XCTAssertEqual(external.presentation?.currentIdx, 0)
        s.turn(.next)
        XCTAssertEqual(external.presentation?.currentIdx, 1)
        s.close()
        XCTAssertEqual(progress.entries["Other"]?.page, 1, "close saves without waiting")
        XCTAssertNil(external.presentation)
        // A late settle from a dismissing engine must not re-project.
        s.engineDidSettle(on: 2)
        XCTAssertNil(external.presentation)
    }

    /// Another device read on while this reader stayed open where it was:
    /// coming back to the app adopts that position, and closing (or the
    /// flush on the way to the background) must not write the untouched
    /// page over it as the newest.
    func testAReaderThatStayedPutKeepsAnotherDevicesNewerPosition() async throws {
        progress.record(path: "Long", page: 2, total: 10)
        let ts = try XCTUnwrap(progress.entries["Long"]?.ts)
        let s = await loaded("Long")
        XCTAssertEqual(s.currentIdx, 2)
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: ts + 1)
        s.flush()
        XCTAssertEqual(progress.entries["Long"]?.page, 7)
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 7)
        XCTAssertEqual(progress.entries["Long"]?.ts, ts + 1)
    }

    /// The same for a book this device had no position for, and after a
    /// save of the reader's own.
    func testAnUnmovedReaderNeverOverwritesAPositionThatArrivedLater() async throws {
        let first = await loaded("Long")
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 5)
        first.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 7, "opened without a position")

        let s = await loaded("Other")
        s.turn(.next)
        s.flush()
        let ts = try XCTUnwrap(progress.entries["Other"]?.ts)
        progress.mergeRemote(path: "Other", page: 3, total: 4, ts: ts + 1)
        s.close()
        XCTAssertEqual(progress.entries["Other"]?.page, 3, "saved, then overtaken")
    }

    /// Turning the device is not reading on: entering spread mode moves to
    /// the first page of the pair, and saving that as a new position put it
    /// over the other device's — whether that one had arrived yet or not.
    func testARotationAloneIsNotSavedAsANewPosition() async throws {
        progress.record(path: "Long", page: 3, total: 10)
        let ts = try XCTUnwrap(progress.entries["Long"]?.ts)
        let s = await loaded("Long")
        s.viewportChanged(Self.landscape)
        XCTAssertEqual(s.currentIdx, 2, "first page of the pair")
        s.flush()
        XCTAssertEqual(progress.entries["Long"]?.page, 3)
        XCTAssertEqual(progress.entries["Long"]?.ts, ts, "not a newer position")

        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: ts + 1)
        s.viewportChanged(Self.portrait)
        s.viewportChanged(Self.landscape)
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 7)
    }

    /// A turn still waiting to be saved is not lost to a rotation, and one
    /// made after it is saved as always.
    func testATurnBesideARotationIsSaved() async {
        progress.record(path: "Long", page: 2, total: 10)
        let s = await loaded("Long")
        s.turn(.next)
        s.viewportChanged(Self.landscape)
        s.flush()
        XCTAssertEqual(progress.entries["Long"]?.lastVisible, 3, "turned, then rotated")
        s.turn(.next)
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 4)
    }

    /// A page turned after that is this reader's own news and is saved. It
    /// is the one after page 7, where the reader has followed the other
    /// device.
    func testATurnAfterAnotherDevicesPositionIsSaved() async throws {
        progress.record(path: "Long", page: 2, total: 10)
        let ts = try XCTUnwrap(progress.entries["Long"]?.ts)
        let s = await loaded("Long")
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: ts + 1)
        s.turn(.next)
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 8)
    }

    // MARK: - Where another device went on

    /// Answers `canOffer` for the sessions of `reading`.
    private var canOffer: (String) -> Bool = { _ in true }
    /// Answers `knowsHidden`, the same way.
    private var knowsHidden = true
    /// The other books those sessions asked for.
    private var hops: [ReaderHop] = []

    /// A loaded session as `ReaderScreen` makes it: books are named from
    /// the library, here one that holds the same tree.
    private func reading(_ path: String, fromStart: Bool = false, hop: ReaderHop? = nil,
                         viewport: CGSize = ReaderSessionTests.portrait) async throws -> ReaderSession {
        let session = try await opening(path, fromStart: fromStart, hop: hop)
        await session.load(viewport: viewport)
        return session
    }

    /// The same before it has loaded.
    private func opening(_ path: String, fromStart: Bool = false,
                         hop: ReaderHop? = nil) async throws -> ReaderSession {
        let host = "session-\(UUID().uuidString.lowercased())"
        let nodes = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.tree))
        let tree = StubURLProtocol.json(["kind": "tree", "nodes": nodes, "generation": 1])
        let ok = StubURLProtocol.json(["status": "ok"])
        StubURLProtocol.handler = { $0.url?.path == "/api/v1/tree" ? tree : ok }
        let library = LibraryStore(api: StubURLProtocol.api(host: host))
        await library.load()
        try? FileManager.default.removeItem(
            at: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(LibraryStore.snapshotFileName(host: host)))
        XCTAssertEqual(library.tree.count, Self.tree.count)
        return ReaderSession(
            path: path,
            deps: .init(api: StubURLProtocol.api(), tree: Self.tree, progress: progress,
                        offline: offline, originalImages: false, external: nil, pipeline: pipeline,
                        canOffer: { [unowned self] in canOffer($0) },
                        knowsHidden: { [unowned self] in knowsHidden },
                        fullTitle: { WorkTitle.full($0, in: library) },
                        openBook: { [unowned self] in hops.append($0); return true }),
            prefs: prefs, startFromBeginning: fromStart, hop: hop)
    }

    /// `Long` on page 2 since 1000, turned once.
    private func readingLongFromPage3() async throws -> ReaderSession {
        progress.nowMs = { 1500 }
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = try await reading("Long")
        s.turn(.next)
        XCTAssertEqual(s.currentIdx, 3)
        return s
    }

    /// Nobody has turned a page yet: the reader goes where the reading
    /// went on. That is no reading of its own.
    func testFollowsANewerPageBeforeTheFirstTurn() async throws {
        let puts = countingPuts()
        defer { progress.attach(nil) }
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = try await reading("Long")
        XCTAssertEqual(s.currentIdx, 2)
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        XCTAssertEqual(s.currentIdx, 7)
        XCTAssertNil(s.elsewhere)
        XCTAssertEqual(s.wayBack?.text, "Long 3ページへ戻る")

        // Once: there is one way back to keep.
        progress.mergeRemote(path: "Long", page: 9, total: 10, ts: 3000)
        XCTAssertEqual(s.currentIdx, 7)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Long 10ページへ")

        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 9)
        XCTAssertEqual(progress.entries["Long"]?.ts, 3000)
        await settle()
        XCTAssertEqual(puts(), 0)
    }

    /// Also when the two devices count the pages of the book differently.
    func testFollowingLeavesTheOtherDevicesPositionAsItIs() async throws {
        for total in [10, 12] {
            let ts = 2000 + total
            progress.mergeRemote(path: "Long", page: 2, total: 10, ts: ts - 1)
            let s = try await reading("Long")
            progress.mergeRemote(path: "Long", page: 7, total: total, ts: ts)
            XCTAssertEqual(s.currentIdx, 7)
            s.close()
            XCTAssertEqual(progress.entries["Long"]?.page, 7)
            XCTAssertEqual(progress.entries["Long"]?.total, total)
            XCTAssertEqual(progress.entries["Long"]?.ts, ts)
        }
    }

    func testFollowsIntoAnotherChapterOfTheWork() async throws {
        let s = try await reading("Lib/Series/ch1")
        XCTAssertEqual(s.chapterTitle, "ch1")
        progress.mergeRemote(path: "Lib/Series/ch2", page: 1, total: 2, ts: 2000)
        XCTAssertEqual(s.counterText, "2 / 2")
        XCTAssertEqual(s.chapterTitle, "ch2")
        XCTAssertEqual(s.wayBack?.text, "ch1 1ページへ戻る")
    }

    /// A position that arrives while the pages are still loading counts,
    /// too.
    func testFollowsWhatArrivedWhileLoading() async throws {
        let s = try await opening("Lib/Series/ch1")
        progress.mergeRemote(path: "Lib/Series/ch2", page: 1, total: 2, ts: 2000)
        await s.load(viewport: Self.portrait)
        XCTAssertEqual(s.chapterTitle, "ch2")
        XCTAssertEqual(s.counterText, "2 / 2")
    }

    /// Following must not open what is hidden, either.
    func testNeverFollowsIntoAHiddenChapter() async throws {
        canOffer = { !ServerPath.same($0, "Lib/Series/ch2") }
        let s = try await reading("Lib/Series/ch1")
        progress.mergeRemote(path: "Lib/Series/ch2", page: 1, total: 2, ts: 2000)
        XCTAssertEqual(s.chapterTitle, "ch1")
        XCTAssertNil(s.elsewhere)
        XCTAssertNil(s.wayBack)
    }

    func testBookOpenedFromTheStartIsOnlyOffered() async throws {
        let s = try await reading("Long", fromStart: true)
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        XCTAssertEqual(s.currentIdx, 0)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Long 8ページへ")
    }

    func testAfterATurnTheNewerPageIsOnlyOffered() async throws {
        let turns: [(String, (ReaderSession) -> Void)] = [
            ("tap", { $0.turn(.next) }),
            ("swipe", { $0.engineDidSettle(on: 3) }),
            ("scrubber", { $0.scrub(to: 3) }),
        ]
        progress.nowMs = { 1500 }
        for (n, (name, turn)) in turns.enumerated() {
            let base = 10_000 * (n + 1)
            progress.mergeRemote(path: "Long", page: 2, total: 10, ts: base)
            let s = try await reading("Long")
            XCTAssertEqual(s.currentIdx, 2, name)
            turn(s)
            progress.mergeRemote(path: "Long", page: 7, total: 10, ts: base + 1)
            XCTAssertEqual(s.currentIdx, 3, name)
            XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Long 8ページへ", name)
            s.close()
        }
    }

    func testOldOrVisibleOrImpossiblePagesChangeNothing() async throws {
        func expectNothing(_ s: ReaderSession, at page: Int, _ message: String,
                           line: UInt = #line) {
            XCTAssertEqual(s.currentIdx, page, message, line: line)
            XCTAssertNil(s.elsewhere, message, line: line)
            XCTAssertNil(s.wayBack, message, line: line)
        }
        progress.mergeRemote(path: "Lib/Series/ch1", page: 1, total: 3, ts: 2000)
        let old = try await reading("Lib/Series/ch1")
        progress.mergeRemote(path: "Lib/Series/ch2", page: 1, total: 2, ts: 1500)
        XCTAssertEqual(progress.entries["Lib/Series/ch2"]?.page, 1)
        expectNothing(old, at: 1, "older than what the work was last read at")
        old.close()

        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 3000)
        let spread = try await reading("Long", viewport: Self.landscape)
        XCTAssertEqual(spread.work?.spreads[spread.currentSpread], [2, 3])
        progress.mergeRemote(path: "Long", page: 3, total: 10, ts: 4000)
        expectNothing(spread, at: 2, "on screen already")
        progress.mergeRemote(path: "Long", page: 10, total: 11, ts: 5000)
        expectNothing(spread, at: 2, "no such page")
    }

    func testAnotherWorkIsOfferedOnlyWhenNewest() async throws {
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = try await reading("Long")
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 500)
        XCTAssertNil(s.elsewhere)
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Other 3ページへ")
        progress.mergeRemote(path: "Lib/Series/ch2", page: 1, total: 2, ts: 3000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Series ch2 2ページへ")
        XCTAssertEqual(s.currentIdx, 2)
        XCTAssertEqual(hops, [])
    }

    func testTheOfferLeadsThereAndBack() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        s.followElsewhere()
        XCTAssertEqual(s.currentIdx, 7)
        XCTAssertNil(s.elsewhere)
        XCTAssertEqual(s.wayBack?.text, "Long 4ページへ戻る")
        s.flush()
        XCTAssertEqual(progress.entries["Long"]?.ts, 2000, "still the other device's")

        s.goBack()
        XCTAssertEqual(s.currentIdx, 3)
        XCTAssertNil(s.wayBack)
        s.flush()
        XCTAssertEqual(progress.entries["Long"]?.page, 3)
        XCTAssertGreaterThan(try XCTUnwrap(progress.entries["Long"]?.ts), 2000)

        // There and back before the first save in between.
        progress.mergeRemote(path: "Long", page: 8, total: 10, ts: 3000)
        s.followElsewhere()
        XCTAssertEqual(s.currentIdx, 8)
        s.goBack()
        s.flush()
        XCTAssertEqual(progress.entries["Long"]?.page, 3)
        XCTAssertGreaterThan(try XCTUnwrap(progress.entries["Long"]?.ts), 3000)
    }

    /// Read on here past the page of the 札, which is still there. A look at
    /// that page is not where the reading went on from, until it is turned.
    func testAnOfferLeftBehindTakesNoPositionBack() async throws {
        let cases: [(name: String, isSaved: Bool, turnsThere: Int, page: Int, ts: Int)] = [
            ("closed there", true, 0, 7, 3000),
            ("tapped before the last turn was saved", false, 0, 7, 3000),
            ("read on there", true, 1, 5, 4000),
            ("gone back", true, -1, 7, 3000),
        ]
        for (n, c) in cases.enumerated() {
            let scope = "\(Self.scope).\(n)"
            progress = ReadingProgressStore(scopeProvider: { scope })
            defer {
                UserDefaults.standard.removeObject(
                    forKey: ReadingProgressStore.storageKey(scope: scope))
            }
            let s = try await readingLongFromPage3()
            progress.mergeRemote(path: "Long", page: 4, total: 10, ts: 2000)
            progress.nowMs = { 3000 }
            for _ in 0..<4 { s.turn(.next) }
            if c.isSaved { s.flush() }
            XCTAssertEqual(progress.entries["Long"]?.page, c.isSaved ? 7 : 4, c.name)
            XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Long 5ページへ", c.name)

            s.followElsewhere()
            XCTAssertEqual(s.currentIdx, 4, c.name)
            XCTAssertEqual(s.wayBack?.text, "Long 8ページへ戻る", c.name)
            progress.nowMs = { 4000 }
            if c.turnsThere < 0 { s.goBack() }
            for _ in 0..<max(c.turnsThere, 0) { s.turn(.next) }
            s.close()
            XCTAssertEqual(progress.entries["Long"]?.page, c.page, c.name)
            XCTAssertEqual(progress.entries["Long"]?.ts, c.ts, c.name)
        }
    }

    /// The same when the 札 leads to an earlier volume: the later one stays
    /// the one to go on with.
    func testAnOfferOfAnEarlierVolumeTakesNoPositionBack() async throws {
        let (ch1, ch2) = ("Lib/Series/ch1", "Lib/Series/ch2")
        progress.nowMs = { 1500 }
        let s = try await reading(ch2)
        s.turn(.next)
        progress.mergeRemote(path: ch1, page: 1, total: 3, ts: 2000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: ch1 2ページへ")
        progress.nowMs = { 3000 }
        s.turn(.previous)
        s.flush()
        XCTAssertEqual(progress.lastRead?.path, ch2)

        progress.nowMs = { 4000 }
        s.followElsewhere()
        XCTAssertEqual(s.chapterTitle, "ch1")
        s.flush()
        XCTAssertEqual(progress.lastRead?.path, ch2, "only looked at")
        XCTAssertEqual(progress.entries[ch1]?.ts, 2000)
        s.turn(.next)
        s.close()
        XCTAssertEqual(progress.lastRead?.path, ch1, "read on there")
        XCTAssertEqual(progress.entries[ch1]?.page, 2)
        XCTAssertEqual(progress.entries[ch2]?.page, 0)
    }

    /// Tapped in a volume that was only looked into or gone past: that one
    /// keeps its position, as it does without the 札.
    func testAnOfferSavesNoVolumeOnlyLookedInto() async throws {
        let ways: [(String, left: Int, (ReaderSession) -> Void)] = [
            ("turned", 2, { s in for _ in 0..<2 { s.turn(.next) } }),
            ("button", 1, { $0.goToNextChapter() }),
        ]
        for (n, (way, left, goOn)) in ways.enumerated() {
            let (a, b) = ("S\(n)/a", "S\(n)/b")
            let base = 10_000 * (n + 1)
            progress.mergeRemote(path: b, page: 5, total: 6, ts: base)
            let s = await readingVolumes([(a, 3), (b, 6)], from: a)
            s.turn(.next)
            progress.mergeRemote(path: a, page: 0, total: 3, ts: base + 1000)
            XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: a 1ページへ", way)
            progress.nowMs = { base + 2000 }
            goOn(s)
            XCTAssertEqual(s.chapterTitle, "b", way)
            s.followElsewhere()
            XCTAssertEqual(s.counterText, "1 / 3", way)
            s.close()
            XCTAssertEqual(progress.entries[b]?.page, 5, way)
            XCTAssertEqual(progress.entries[b]?.ts, base, way)
            XCTAssertEqual(progress.entries[a]?.page, left, way)
        }
    }

    /// The same where the look leads into the volume of the 札.
    func testAnOfferTappedInALookBackTakesNoPositionBack() async throws {
        let s = await readingVolumes([("S/a", 4), ("S/b", 3)], from: "S/b")
        s.turn(.next)
        progress.mergeRemote(path: "S/a", page: 1, total: 4, ts: 2000)
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: a 2ページへ")
        progress.nowMs = { 3000 }
        s.turn(.previous)
        s.flush()
        XCTAssertEqual(progress.lastRead?.path, "S/b")
        progress.nowMs = { 4000 }
        s.turn(.previous)
        XCTAssertEqual(s.counterText, "4 / 4")
        s.followElsewhere()
        XCTAssertEqual(s.counterText, "2 / 4")
        s.close()
        XCTAssertEqual(progress.lastRead?.path, "S/b")
        XCTAssertEqual(progress.entries["S/a"]?.page, 1)
        XCTAssertEqual(progress.entries["S/a"]?.ts, 2000)
    }

    /// Turned to the page this volume was left at: it is read again now.
    func testTurningOnFromAnOfferMakesItsVolumeTheNewest() async throws {
        progress.nowMs = { 1500 }
        let s = await readingVolumes([("S/a", 4), ("S/b", 3)], from: "S/a")
        s.turn(.next)
        progress.mergeRemote(path: "S/a", page: 2, total: 4, ts: 2000)
        progress.nowMs = { 3000 }
        for _ in 0..<3 { s.turn(.next) }
        s.flush()
        XCTAssertEqual(progress.entries["S/a"]?.page, 3)
        XCTAssertEqual(progress.lastRead?.path, "S/b")
        progress.nowMs = { 4000 }
        s.followElsewhere()
        XCTAssertEqual(s.counterText, "3 / 4")
        s.flush()
        XCTAssertEqual(progress.lastRead?.path, "S/b")
        s.turn(.next)
        s.close()
        XCTAssertEqual(progress.lastRead?.path, "S/a")
        XCTAssertEqual(progress.entries["S/a"]?.page, 3)
    }

    /// Another device stored the first page of the last pair. Turned on from
    /// there, the volume is read to its end; its position is as it came.
    func testTurningOutOfTheOfferedVolumeFinishesIt() async throws {
        progress.nowMs = { 1500 }
        let s = await readingVolumes([("S/a", 4), ("S/b", 5)], from: "S/b", viewport: Self.landscape)
        s.turn(.next)
        progress.mergeRemote(path: "S/a", page: 2, total: 4, ts: 2000)
        progress.nowMs = { 3000 }
        s.turn(.next)
        s.flush()
        XCTAssertEqual(progress.lastRead?.path, "S/b")
        s.followElsewhere()
        XCTAssertEqual(s.work?.spreads[safe: s.currentSpread], [2, 3])
        XCTAssertEqual(progress.entries["S/a"]?.isFinished, false)
        s.turn(.next)
        XCTAssertEqual(s.chapterTitle, "b")
        XCTAssertEqual(progress.entries["S/a"]?.isFinished, true)
        XCTAssertEqual(progress.entries["S/a"]?.page, 2)
        XCTAssertEqual(progress.entries["S/a"]?.ts, 2000)
        s.close()
        XCTAssertEqual(progress.lastRead?.path, "S/b")
    }

    /// The page of the 札 is the second of its pair, and the device is turned
    /// to and fro: still nobody has turned a page.
    func testTurningTheDeviceAtAnOfferTakesNoPositionBack() async throws {
        progress.nowMs = { 1500 }
        progress.mergeRemote(path: "Long", page: 4, total: 10, ts: 1000)
        let s = try await reading("Long", viewport: Self.landscape)
        s.turn(.next)
        progress.mergeRemote(path: "Long", page: 3, total: 10, ts: 2000)
        progress.nowMs = { 3000 }
        s.turn(.next)
        s.followElsewhere()
        XCTAssertEqual(s.work?.spreads[safe: s.currentSpread], [2, 3])
        XCTAssertEqual(s.currentIdx, 3)
        for viewport in [Self.portrait, Self.landscape] {
            s.viewportChanged(viewport)
            s.flush()
        }
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 8)
        XCTAssertEqual(progress.entries["Long"]?.ts, 3000)
    }

    /// A swipe that no finger can take back has gone on, too.
    func testAnOfferTappedDuringASlideKeepsThePageSlidTo() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Long", page: 4, total: 10, ts: 2000)
        progress.nowMs = { 3000 }
        s.turn(.next)
        s.flush()
        XCTAssertNotNil(s.elsewhere)
        s.engineWillBeginDragging()
        s.engineDidChangeSpread(5, userInitiated: true)
        s.followElsewhere()
        XCTAssertEqual(s.currentIdx, 4)
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 5)
        XCTAssertEqual(progress.entries["Long"]?.ts, 3000)
    }

    /// The 札 of another book opens it at its saved page, and from there one
    /// leads back to the very page that was left.
    func testAnotherBookOpensAndLeadsBack() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        s.followElsewhere()
        XCTAssertEqual(hops, [ReaderHop(path: "Other", back: .init(path: "Long", page: 3))])
        XCTAssertEqual(progress.entries["Long"]?.page, 3, "saved before the book goes")

        let other = try await reading("Other", hop: hops[0])
        XCTAssertEqual(other.currentIdx, 2)
        XCTAssertEqual(other.wayBack?.text, "Long 4ページへ戻る")
        // Read on elsewhere meanwhile: back is still the page left here.
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 9000)
        other.goBack()
        XCTAssertEqual(hops.last, ReaderHop(path: "Long", page: 3))

        let back = try await reading("Long", hop: hops.last)
        XCTAssertEqual(back.currentIdx, 3)
        XCTAssertNil(back.wayBack)
        back.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 3, "going back was a choice")
        XCTAssertGreaterThan(try XCTUnwrap(progress.entries["Long"]?.ts), 9000)
    }

    /// The page promised is the second of two: they open together, not the
    /// two of the saved page, and it is the one that is saved.
    func testAPromisedPageOpensInItsSpread() async throws {
        progress.nowMs = { 1500 }
        progress.mergeRemote(path: "Long", page: 8, total: 10, ts: 1000)
        let saved = try await reading("Long", viewport: Self.landscape)
        let pairs = try XCTUnwrap(saved.work).spreads
        XCTAssertEqual(pairs[safe: saved.currentSpread]?.contains(8), true)
        saved.close()
        let pair = try XCTUnwrap(pairs.dropFirst().first { $0.count == 2 && !$0.contains(8) })

        let s = try await reading("Long", hop: ReaderHop(path: "Long", page: pair[1]),
                                  viewport: Self.landscape)
        XCTAssertEqual(s.work?.spreads[safe: s.currentSpread], pair)
        XCTAssertEqual(s.currentIdx, pair[1])
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, pair[1])
        XCTAssertGreaterThan(try XCTUnwrap(progress.entries["Long"]?.ts), 1000)
    }

    /// The page on screen was picked from the page list: nobody has gone on
    /// from it, and the reader still goes where the reading did.
    func testPickingThePageOnScreenIsNoTurn() async throws {
        for (viewport, ts) in [(Self.portrait, 1000), (Self.landscape, 3000)] {
            progress.mergeRemote(path: "Long", page: 2, total: 10, ts: ts)
            let s = try await reading("Long", viewport: viewport)
            XCTAssertEqual(s.currentIdx, 2)
            // As `OverviewView` does.
            s.goTo(page: 2, animated: false)
            XCTAssertEqual(s.currentIdx, 2)
            progress.mergeRemote(path: "Long", page: 7, total: 10, ts: ts + 1000)
            XCTAssertEqual(s.currentIdx, 7)
            XCTAssertNil(s.elsewhere)
            XCTAssertEqual(s.wayBack?.text, "Long 3ページへ戻る")
            s.close()
            XCTAssertEqual(progress.entries["Long"]?.ts, ts + 1000, "nor a reading of its own")
        }
    }

    /// The chapter that was left still has its record, older than the one
    /// of the chapter that was turned down: going back must outdo that one.
    func testGoingBackToAChapterMakesItsRecordTheNewest() async throws {
        _ = countingPuts()
        defer { progress.attach(nil) }
        progress.nowMs = { 1500 }
        let s = try await reading("Lib/Series/ch1")
        s.turn(.next)
        s.flush()
        XCTAssertEqual(progress.entries["Lib/Series/ch1"]?.ts, 1500)
        progress.mergeRemote(path: "Lib/Series/ch2", page: 1, total: 2, ts: 2000)
        s.followElsewhere()
        XCTAssertEqual(s.chapterTitle, "ch2")
        s.flush()
        XCTAssertEqual(progress.lastRead?.path, "Lib/Series/ch2", "going there is no choice yet")

        s.goBack()
        XCTAssertEqual(s.chapterTitle, "ch1")
        XCTAssertEqual(s.counterText, "2 / 3")
        s.close()
        XCTAssertEqual(progress.lastRead?.path, "Lib/Series/ch1")
        XCTAssertEqual(progress.entries["Lib/Series/ch1"]?.page, 1)
        XCTAssertGreaterThan(try XCTUnwrap(progress.entries["Lib/Series/ch1"]?.ts), 2000)
        XCTAssertEqual(progress.entries["Lib/Series/ch2"]?.ts, 2000)
        let sent = await eventually { self.progress.entries["Lib/Series/ch1"]?.unsent == false }
        XCTAssertTrue(sent)
        let last = StubURLProtocol.requests.last { $0.request.httpMethod == "PUT" }
        XCTAssertEqual(StubURLProtocol.decodedBody(last)?["ts"] as? Int,
                       progress.entries["Lib/Series/ch1"]?.ts)
    }

    /// Another device reads on in the chapter gone to: going back leaves its
    /// record as it came.
    func testGoingBackLeavesNewsOfTheChapterItLeaves() async throws {
        let (ch1, ch2) = ("Lib/Series/ch1", "Lib/Series/ch2")
        progress.nowMs = { 1500 }
        let s = try await reading(ch1)
        s.turn(.next)
        s.flush()
        progress.mergeRemote(path: ch2, page: 1, total: 2, ts: 2000)
        s.followElsewhere()
        progress.nowMs = { 2500 }
        s.turn(.previous)
        s.flush()
        XCTAssertEqual(progress.entries[ch2]?.page, 0)
        XCTAssertEqual(progress.entries[ch2]?.ts, 2500)

        progress.mergeRemote(path: ch2, page: 1, total: 2, ts: 3000)
        s.goBack()
        XCTAssertEqual(s.chapterTitle, "ch1")
        s.close()
        XCTAssertEqual(progress.entries[ch2]?.page, 1)
        XCTAssertEqual(progress.entries[ch2]?.ts, 3000)
        XCTAssertEqual(progress.lastRead?.path, ch1)
    }

    /// The same between two books, saved without waiting for the close.
    func testGoingBackToABookMakesItsRecordTheNewest() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        s.followElsewhere()
        XCTAssertEqual(progress.entries["Long"]?.ts, 1500)
        let other = try await reading("Other", hop: hops.last)
        other.goBack()
        XCTAssertEqual(progress.lastRead?.path, "Other")

        let back = try await reading("Long", hop: hops.last)
        XCTAssertEqual(back.currentIdx, 3)
        let saved = await eventually { self.progress.lastRead?.path == "Long" }
        XCTAssertTrue(saved)
        XCTAssertEqual(progress.entries["Long"]?.page, 3)
        let ts = try XCTUnwrap(progress.entries["Long"]?.ts)
        XCTAssertGreaterThan(ts, 2000)
        back.close()
        XCTAssertEqual(progress.entries["Long"]?.ts, ts, "once")
    }

    /// The page the way back names is gone from the book: it opens at the
    /// first one, which nobody chose.
    func testAWayBackToALostPageKeepsTheRecord() async throws {
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 1000)
        let s = try await reading("Long", hop: ReaderHop(path: "Long", page: 12))
        XCTAssertEqual(s.currentIdx, 0)
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 7)
        XCTAssertEqual(progress.entries["Long"]?.ts, 1000)
    }

    /// The store has moved on to the next account, the reader is still
    /// closing: what that account reads is not shown in it.
    func testAReaderHearsNothingOfTheNextAccount() async throws {
        var scope = Self.scope
        progress = ReadingProgressStore(scopeProvider: { scope })
        let s = try await reading("Long")
        scope = "reader-session.next|anon"
        defer {
            UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
        }
        progress.scopeChanged()
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 3000)
        XCTAssertEqual(s.currentIdx, 0)
        XCTAssertNil(s.elsewhere)
        XCTAssertNil(s.wayBack)
    }

    func testTheOfferGoesAtTheNinthTurn() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        for n in 1...8 {
            s.turn(n.isMultiple(of: 2) ? .previous : .next)
            XCTAssertNotNil(s.elsewhere, "turn \(n)")
        }
        s.turn(.next)
        XCTAssertNil(s.elsewhere)
    }

    func testAnOfferForAHiddenOrMissingBookIsDropped() async throws {
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = try await reading("Long")
        canOffer = { !ServerPath.same($0, "Other") }
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        XCTAssertNil(s.elsewhere)

        canOffer = { _ in true }
        s.recheckOffers()
        XCTAssertNil(s.elsewhere)
        progress.mergeRemote(path: "Other", page: 3, total: 4, ts: 3000)
        XCTAssertNotNil(s.elsewhere)
        s.recheckOffers()
        XCTAssertNotNil(s.elsewhere, "nothing has changed")
        canOffer = { !ServerPath.same($0, "Other") }
        nonisolated(unsafe) var changes = 0
        withObservationTracking { _ = s.elsewhere } onChange: { changes += 1 }
        s.recheckOffers()
        XCTAssertNil(s.elsewhere)
        XCTAssertEqual(changes, 1, "the screen is told")

        canOffer = { _ in true }
        let hop = ReaderHop(path: "Other", back: .init(path: "Long", page: 2))
        let other = try await reading("Other", hop: hop)
        XCTAssertNotNil(other.wayBack)
        canOffer = { !ServerPath.same($0, "Long") }
        other.recheckOffers()
        XCTAssertNil(other.wayBack)
        let later = try await reading("Other", hop: hop)
        XCTAssertNil(later.wayBack, "hidden before it opened")
    }

    /// While it is not known what is hidden by now, no other book is named.
    /// The open one is no secret.
    func testNoOtherBookIsNamedWhileTheHiddenOnesAreUnknown() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        XCTAssertNotNil(s.elsewhere)
        knowsHidden = false
        s.recheckOffers()
        XCTAssertNil(s.elsewhere)
        progress.mergeRemote(path: "Other", page: 3, total: 4, ts: 3000)
        XCTAssertNil(s.elsewhere)
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 4000)
        s.recheckOffers()
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Long 8ページへ")
        knowsHidden = true
        s.recheckOffers()
        XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Long 8ページへ", "the later news")
    }

    /// News of another book that came while the hidden ones were unknown is
    /// judged again once they are known.
    func testWithheldNewsIsJudgedOnceTheHiddenOnesAreKnown() async throws {
        let offer = "別の端末の続き: Other 3ページへ"
        let rounds: [(String, (ReaderSession) -> Void, String?)] = [
            ("nothing else happened", { _ in }, offer),
            // The clock of this test stands still, so the turn's own record
            // does not outdo the news.
            ("read on here", { $0.turn(.next) }, nil),
            ("hidden", { [unowned self] _ in canOffer = { !ServerPath.same($0, "Other") } }, nil),
        ]
        progress.nowMs = { 1500 }
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        for (n, (name, meanwhile, expected)) in rounds.enumerated() {
            canOffer = { _ in true }
            let s = try await reading("Long")
            knowsHidden = false
            progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000 + n)
            meanwhile(s)
            s.recheckOffers()
            XCTAssertNil(s.elsewhere, name)
            knowsHidden = true
            s.recheckOffers()
            XCTAssertEqual(s.elsewhere?.text, expected, name)
            s.close()
        }
    }

    /// News held back is later than the offer that was up: that one does not
    /// come back, also when the news itself is given up.
    func testNewsHeldBackReplacesTheOfferThatWasUp() async throws {
        progress.nowMs = { 1500 }
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        for (n, turnsOn) in [false, true].enumerated() {
            let ts = 2000 + n * 1000
            let s = try await reading("Long")
            progress.mergeRemote(path: "Other", page: 2, total: 4, ts: ts)
            XCTAssertEqual(s.elsewhere?.text, "別の端末の続き: Other 3ページへ")
            knowsHidden = false
            s.recheckOffers()
            progress.mergeRemote(path: "Other", page: 3, total: 4, ts: ts + 500)
            if turnsOn { s.turn(.next) }
            XCTAssertNil(s.elsewhere)
            knowsHidden = true
            s.recheckOffers()
            XCTAssertEqual(s.elsewhere?.text, turnsOn ? nil : "別の端末の続き: Other 4ページへ",
                           "turned: \(turnsOn)")
            s.close()
        }
    }

    /// An offer that was up already only goes out of sight meanwhile. It is
    /// ended by what ends it at other times.
    func testAnOfferComesBackOnceTheHiddenOnesAreKnown() async throws {
        let s = try await readingLongFromPage3()
        func unknown(_ meanwhile: () -> Void) {
            knowsHidden = false
            s.recheckOffers()
            XCTAssertNil(s.elsewhere)
            meanwhile()
            XCTAssertNil(s.elsewhere)
            knowsHidden = true
            s.recheckOffers()
        }
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        let offer = try XCTUnwrap(s.elsewhere)
        unknown { s.followElsewhere() }
        XCTAssertEqual(s.elsewhere, offer)
        XCTAssertEqual(hops, [], "nothing was there to tap")
        unknown { for n in 1...8 { s.turn(n.isMultiple(of: 2) ? .previous : .next) } }
        XCTAssertEqual(s.elsewhere, offer)
        unknown { s.turn(.next) }
        XCTAssertNil(s.elsewhere, "the ninth turn")

        progress.mergeRemote(path: "Other", page: 3, total: 4, ts: 3000)
        XCTAssertNotNil(s.elsewhere)
        unknown { canOffer = { !ServerPath.same($0, "Other") } }
        XCTAssertNil(s.elsewhere, "hidden")
    }

    /// What was held back for one account is not shown to the next.
    func testNothingHeldBackIsShownToTheNextAccount() async throws {
        for isUp in [true, false] {
            var scope = Self.scope
            progress = ReadingProgressStore(scopeProvider: { scope })
            let s = try await reading("Long")
            knowsHidden = isUp
            progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
            XCTAssertEqual(s.elsewhere != nil, isUp)
            knowsHidden = false
            s.recheckOffers()
            scope = "reader-session.next|anon"
            progress.scopeChanged()
            knowsHidden = true
            s.recheckOffers()
            XCTAssertNil(s.elsewhere, "was up: \(isUp)")
            UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
            UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        }
    }

    /// One finger takes the strip over `spreads` and lets go of it.
    private func drag(_ s: ReaderSession, over spreads: [Int]) {
        s.engineWillBeginDragging()
        for spread in spreads { s.engineDidChangeSpread(spread, userInitiated: true) }
    }

    /// The same, and it lands on the last of them.
    private func swipe(_ s: ReaderSession, over spreads: Int...) {
        drag(s, over: spreads)
        s.engineDidSettle(on: s.currentSpread)
    }

    /// A finger that takes the strip past the midpoint and back has not
    /// turned a page.
    func testASwipeTakenBackIsNoTurn() async throws {
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = try await reading("Long")
        swipe(s, over: 3, 2)
        // Where the neighbours show, a finger gets further than to the next.
        swipe(s, over: 3, 4, 2)
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        XCTAssertEqual(s.currentIdx, 7, "nobody has turned a page yet")
        swipe(s, over: 8, 7)
        swipe(s, over: 8, 9, 7)
        XCTAssertNotNil(s.wayBack)
        swipe(s, over: 8)
        XCTAssertNil(s.wayBack)

        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 3000)
        for _ in 1...9 { swipe(s, over: 7, 8) }
        XCTAssertNotNil(s.elsewhere)
        for n in 1...8 { swipe(s, over: n.isMultiple(of: 2) ? 8 : 7) }
        XCTAssertNotNil(s.elsewhere)
        swipe(s, over: 7)
        XCTAssertNil(s.elsewhere, "the ninth turn")
    }

    /// What comes before a swipe has landed does not undo that it was a
    /// turn: the page is not taken away afterwards.
    func testASwipeOvertakenByAnotherMoveIsATurn() async throws {
        let moves: [(String, (ReaderSession) -> Void, Int)] = [
            ("a turn back", { $0.turn(.previous) }, 2),
            ("a jump back", { $0.scrub(to: 2) }, 2),
            ("a swipe back", { [unowned self] in swipe($0, over: 2) }, 2),
            ("the device turned", { $0.viewportChanged(Self.landscape) }, 2),
        ]
        progress.nowMs = { 1500 }
        for (n, (name, move, page)) in moves.enumerated() {
            let base = 10_000 * (n + 1)
            progress.mergeRemote(path: "Long", page: 2, total: 10, ts: base)
            let s = try await reading("Long")
            drag(s, over: [3])
            move(s)
            XCTAssertEqual(s.currentIdx, page, name)
            progress.mergeRemote(path: "Long", page: 7, total: 10, ts: base + 5000)
            XCTAssertEqual(s.currentIdx, page, name)
            XCTAssertNotNil(s.elsewhere, name)
            s.close()
        }
    }

    /// Every swipe of a quick run counts, and so does the tap that ends one.
    func testSwipesThatDoNotLandCountOneByOne() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        for spread in [4, 5, 6, 7, 8, 7] { drag(s, over: [spread]) }
        s.turn(.previous)
        XCTAssertEqual(s.currentIdx, 6)
        swipe(s, over: 5)
        XCTAssertNotNil(s.elsewhere, "eight turns")
        s.turn(.previous)
        XCTAssertNil(s.elsewhere, "the ninth")
    }

    /// One finger turns once, however many pages it passes.
    func testALongSwipeIsOneTurn() async throws {
        let s = try await readingLongFromPage3()
        progress.mergeRemote(path: "Other", page: 2, total: 4, ts: 2000)
        for n in 1...8 {
            if n.isMultiple(of: 2) { swipe(s, over: 4, 3) } else { swipe(s, over: 4, 5) }
            XCTAssertNotNil(s.elsewhere, "swipe \(n)")
        }
        swipe(s, over: 4, 5)
        XCTAssertNil(s.elsewhere, "the ninth")
    }

    /// The page under a finger that is turning it stays.
    func testNewsDuringASwipeIsOnlyOffered() async throws {
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = try await reading("Long")
        drag(s, over: [3])
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        XCTAssertEqual(s.currentIdx, 3)
        XCTAssertNotNil(s.elsewhere)
    }

    func testReadingOnSettlesTheNewPlace() async throws {
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = try await reading("Long")
        progress.mergeRemote(path: "Long", page: 7, total: 10, ts: 2000)
        XCTAssertEqual(s.currentIdx, 7)
        // Turning the device is not turning a page.
        s.viewportChanged(Self.landscape)
        s.viewportChanged(Self.portrait)
        s.turn(.previous)
        XCTAssertNotNil(s.wayBack)
        s.turn(.next)
        XCTAssertNil(s.wayBack)
    }

    /// Opening a book and closing it again still puts it on the shelf.
    func testOpeningABookRecordsItsFirstPage() async {
        let s = await loaded("Long")
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 0)
        XCTAssertEqual(progress.entries["Long"]?.total, 10)
    }

    /// A book opened at its saved page and closed without a turn (every
    /// launch opens one) stays as old as it was, and nothing is sent.
    func testOpeningAtTheSavedPageAndClosingKeepsTheRecord() async {
        let puts = countingPuts()
        defer { progress.attach(nil) }
        progress.mergeRemote(path: "Long", page: 2, total: 10, ts: 1000)
        let s = await loaded("Long")
        XCTAssertEqual(s.currentIdx, 2)
        s.close()
        await settle()
        XCTAssertEqual(progress.entries["Long"]?.page, 2)
        XCTAssertEqual(progress.entries["Long"]?.ts, 1000)
        XCTAssertEqual(puts(), 0)

        // The count above sees a position that is sent.
        progress.record(path: "Long", page: 3, total: 10)
        let sent = await eventually { puts() == 1 }
        XCTAssertTrue(sent)
    }

    /// Sends positions at once to a server of its own; the closure says how
    /// many it got.
    private func countingPuts() -> () -> Int {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        let host = "resume-\(UUID().uuidString.lowercased())"
        let sync = ProgressSync(api: StubURLProtocol.api(host: host))
        sync.sleep = { _ in }
        progress.attach(sync)
        return {
            StubURLProtocol.requests.filter {
                $0.request.url?.host == host && $0.request.httpMethod == "PUT"
            }.count
        }
    }

    /// Opens `path`, whose record counts other pages than the tree, leaves
    /// the app and closes without a turn: the record is what it was.
    private func assertKeptUnlessTurned(_ path: String, page: Int, total: Int, opensAt local: Int,
                                        pages: Int, file: StaticString = #filePath,
                                        line: UInt = #line) async {
        let puts = countingPuts()
        defer { progress.attach(nil) }
        progress.mergeRemote(path: path, page: page, total: total, ts: 1000)
        let untouched = await loaded(path)
        XCTAssertEqual(untouched.counterText, "\(local + 1) / \(pages)", file: file, line: line)
        untouched.flush()
        untouched.close()
        await settle()
        XCTAssertEqual(progress.entries[path],
                       .init(page: page, total: total, ts: 1000, unsent: false),
                       file: file, line: line)
        XCTAssertEqual(puts(), 0, file: file, line: line)

        let turned = await loaded(path)
        turned.turn(.next)
        turned.close()
        XCTAssertEqual(progress.entries[path]?.page, local + 1, file: file, line: line)
        XCTAssertEqual(progress.entries[path]?.total, pages, file: file, line: line)
        XCTAssertGreaterThan(progress.entries[path]?.ts ?? 0, 1000, file: file, line: line)
        // Taken by the server, or the next book's sync would send it again.
        let sent = await eventually { self.progress.entries[path]?.unsent == false }
        XCTAssertTrue(sent, file: file, line: line)
        XCTAssertEqual(puts(), 1, file: file, line: line)
    }

    /// Pages were added to the book since.
    func testOpeningABookThatGrewKeepsTheRecordUntilATurn() async {
        await assertKeptUnlessTurned("Long", page: 2, total: 8, opensAt: 2, pages: 10)
    }

    /// Pages were removed and the saved one is gone: the book opens at its
    /// first page, which must not replace the position.
    func testOpeningABookThatShrankKeepsTheRecordUntilATurn() async {
        await assertKeptUnlessTurned("Long", page: 12, total: 15, opensAt: 0, pages: 10)
        await assertKeptUnlessTurned("Lib/Series/ch1", page: 4, total: 6, opensAt: 0, pages: 3)
    }

    /// 最初から読む is a choice: the first page is the position from then on.
    func testStartingOverIsSavedWithoutATurn() async {
        progress.mergeRemote(path: "Long", page: 5, total: 10, ts: 1000)
        let s = await loaded("Long", fromStart: true)
        s.close()
        XCTAssertEqual(progress.entries["Long"]?.page, 0)
        XCTAssertGreaterThan(progress.entries["Long"]?.ts ?? 0, 1000)
    }

    /// A server switch closes the reader after the store has moved to the
    /// next account: its last save must not put the book there.
    func testAReaderClosedAfterAnAccountChangeSavesNothing() async {
        var scope = Self.scope
        progress = ReadingProgressStore(scopeProvider: { scope })
        let s = await loaded("Long")
        s.turn(.next)
        scope = "reader-session.next|anon"
        defer {
            UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
        }
        progress.scopeChanged()
        s.close()
        XCTAssertTrue(progress.entries.isEmpty)
    }

    /// The external display moves with the counter — at the start of an
    /// animated turn, not when the strip settles (~0.4 s later per tap,
    /// and never through a burst of taps, whose spring never settles in
    /// between). main published at turn start.
    func testExternalDisplayFollowsTheTurnBeforeTheStripSettles() async {
        let external = ExternalDisplayStore()
        external.markAccessoryPresented()
        let engine = RecordingEngine()
        let s = await loaded("Long", external: external, engine: engine)
        XCTAssertEqual(external.presentation?.currentIdx, 0)
        s.turn(.next)
        XCTAssertEqual(engine.scrolls.last, .init(spread: 1, animated: true),
                       "an animated turn: the engine has not settled")
        await waitUntil(timeout: 1) { external.presentation?.currentIdx == 1 }
        XCTAssertEqual(external.presentation?.currentIdx, 1)
        s.turn(.next)
        s.turn(.next)
        await waitUntil(timeout: 1) { external.presentation?.currentIdx == 3 }
        XCTAssertEqual(external.presentation?.currentIdx, 3, "a burst reaches the display too")
    }

    /// An animated turn the engine makes instant (Reduce Motion, a finger
    /// dragging, no window) settles inside `scroll`: it lands once, and the
    /// turn-start run does not repeat the landing's publish and prefetch.
    func testATurnTheEngineMadeInstantLandsOnce() async {
        let external = ExternalDisplayStore()
        external.markAccessoryPresented()
        let engine = SettlingEngine()
        let s = await loaded("Long", external: external)
        s.engine = engine
        engine.session = s
        var publishes = 0
        let watch = external.$presentation.dropFirst().sink { _ in publishes += 1 }
        s.turn(.next)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(external.presentation?.currentIdx, 1)
        XCTAssertEqual(publishes, 1, "the landing publishes once; nothing runs after it")
        watch.cancel()
    }

    /// With no display connected a turn does not publish until it settles
    /// (no projection to keep up with; `landed()` keeps the presentation
    /// current for a display that attaches later).
    func testTurnStartDoesNotPublishWithoutADisplay() async {
        let external = ExternalDisplayStore()
        let engine = RecordingEngine()
        let s = await loaded("Long", external: external, engine: engine)
        s.turn(.next)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(external.presentation?.currentIdx, 0, "nothing on a screen to follow")
        s.engineDidSettle(on: 1)
        XCTAssertEqual(external.presentation?.currentIdx, 1, "the settle keeps it current")
    }

    /// Portrait keeps the device on single pages either way, but the
    /// external display groups by the setting: it must be re-published.
    func testLandscapeSpreadSettingReachesTheExternalDisplayInPortrait() async {
        let external = ExternalDisplayStore()
        let s = await loaded("Long", external: external, engine: RecordingEngine())
        XCTAssertEqual(s.pageMode, .single)
        XCTAssertEqual(external.presentation?.landscapeSpread, true)
        s.setLandscapeSpread(false)
        XCTAssertEqual(external.presentation?.landscapeSpread, false)
        s.setLandscapeSpread(true)
        XCTAssertEqual(external.presentation?.landscapeSpread, true)
        s.close()
    }

    /// The neighbour setting reaches the external display, and changing it
    /// re-publishes — the projection kept showing neighbours with it off.
    func testNeighbourSettingReachesTheExternalDisplay() async {
        let external = ExternalDisplayStore()
        let s = await loaded("Long", external: external, engine: RecordingEngine())
        XCTAssertEqual(external.presentation?.landscapePeek, prefs.landscapePeek)
        s.setLandscapePeek(false)
        XCTAssertEqual(external.presentation?.landscapePeek, false)
        s.setLandscapePeek(true)
        XCTAssertEqual(external.presentation?.landscapePeek, true)
    }

    // MARK: - Layout mode

    func testModeChangeKeepsPage() async {
        let engine = RecordingEngine()
        let s = await loaded("Other", engine: engine)
        XCTAssertEqual(s.pageMode, .single)
        s.goTo(page: 3, animated: false)
        s.viewportChanged(Self.landscape)
        XCTAssertEqual(s.pageMode, .spread)
        XCTAssertEqual(s.work?.pageMode, .spread)
        XCTAssertEqual(s.currentIdx, 2, "entering spread mode snaps to the pair start")
        XCTAssertEqual(s.currentSpread, 1)
        XCTAssertEqual(s.work?.spreads, [[0, 1], [2, 3]])
        s.viewportChanged(Self.portrait)
        XCTAssertEqual(s.pageMode, .single)
        XCTAssertEqual(s.currentIdx, 2, "the first page of the pair")
        XCTAssertEqual(s.currentSpread, 2)
        XCTAssertEqual(engine.reloads, [0, 1, 2])
    }

    func testLandscapeSpreadSettingRegroups() async {
        let s = await loaded("Other", viewport: Self.landscape)
        XCTAssertEqual(s.work?.spreads.count, 2)
        s.setLandscapeSpread(false)
        XCTAssertFalse(prefs.landscapeSpread)
        XCTAssertEqual(s.pageMode, .single)
        XCTAssertEqual(s.work?.spreads.count, 4)
    }

    func testDirectionChangeUpdatesTapSideAndRelayouts() async {
        let engine = RecordingEngine()
        let s = await loaded("Other", engine: engine)
        s.setDirection(.leftToRight)
        XCTAssertEqual(prefs.direction, .leftToRight)
        XCTAssertFalse(prefs.tapForwardLeft)
        XCTAssertEqual(engine.reloads, [0, 0])
    }

    // MARK: - Image requests

    func testThumbnailWidthSnapsToServerSizes() async throws {
        let s = await loaded("Other")
        let small = try XCTUnwrap(s.thumbnailURL(ofPage: 0, width: 150))
        XCTAssertEqual(small.query, "w=200")
        let mid = try XCTUnwrap(s.thumbnailURL(ofPage: 0, width: 401))
        XCTAssertEqual(mid.query, "w=800")
        XCTAssertEqual(mid.path, "/thumb/Other/p00.jpg")
    }
}

/// An engine that turns every scroll into an instant move and settles at
/// once, inside `scroll` — what ReaderPagerController does under Reduce
/// Motion, a dragging finger or no window.
@MainActor
private final class SettlingEngine: ReaderEngine {
    weak var session: ReaderSession?
    func reloadLayout(scrollTo spread: Int) {}
    func scroll(to spread: Int, animated: Bool) { session?.engineDidSettle(on: spread) }
    func resetZoom(animated: Bool) {}
    func pageGeometryChanged() {}
}

/// Engine double: records every command, never settles on its own.
@MainActor
private final class RecordingEngine: ReaderEngine {
    struct Scroll: Equatable {
        var spread: Int
        var animated: Bool
    }

    var scrolls: [Scroll] = []
    var reloads: [Int] = []
    var zoomResets = 0
    var geometryChanges = 0
    var isStripHeld = false

    func reloadLayout(scrollTo spread: Int) { reloads.append(spread) }

    func scroll(to spread: Int, animated: Bool) {
        scrolls.append(Scroll(spread: spread, animated: animated))
    }

    func resetZoom(animated: Bool) { zoomResets += 1 }

    func pageGeometryChanged() { geometryChanges += 1 }
}
