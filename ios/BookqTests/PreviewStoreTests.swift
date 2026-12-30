import BookqCore
import os
import UIKit
import XCTest
@testable import Bookq

/// `PreviewStore`: which volumes are asked about and how often, and what
/// the device keeps of the answers.
@MainActor
final class PreviewStoreTests: XCTestCase {
    private typealias Response = StubURLProtocol.Response

    private var device: URL!
    private var harnesses: [PreviewHarness] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        device = PreviewHarness.makeDevice()
    }

    override func tearDown() async throws {
        harnesses.forEach { $0.end() }
        harnesses = []
        try? FileManager.default.removeItem(at: device)
        StubURLProtocol.reset()
    }

    /// The app launched on this test's device.
    private func launch(_ server: PreviewServer) -> PreviewHarness {
        let harness = PreviewHarness(server, device: device)
        harnesses.append(harness)
        return harness
    }

    /// Three volumes of one chapter each, read as one work (chapters are
    /// joined from the second folder level down).
    private func series() -> PreviewServer {
        let server = PreviewServer([.init("Lib/Series/v1", pages: 3), .init("Lib/Series/v2", pages: 3),
                                    .init("Lib/Series/v3", pages: 3)])
        server.start()
        return server
    }

    nonisolated private static let page = TestPicture.jpeg([120, 120, 120],
                                                           size: PreviewServer.pageSize)

    nonisolated private static func empty(_ status: Int, _ headers: [String: String] = [:]) -> Response {
        .init(status: status, body: Data(), headers: headers)
    }

    // MARK: - Which volumes

    func testOnlyThisVolumeAndTheNextAreAsked() async throws {
        let server = series()
        let app = launch(server)
        func asked() -> [Int] {
            ["Lib/Series/v1", "Lib/Series/v2", "Lib/Series/v3"].map { server.previewRequests($0).count }
        }
        let (session, _) = try await app.openReader("Lib/Series/v1")
        XCTAssertEqual(session.work?.chapters.count, 3)

        var done = await eventually { asked()[0] == 1 }
        XCTAssertTrue(done, "the volume on screen is asked about at once")
        await settle()
        XCTAssertEqual(asked(), [1, 0, 0], "the next one waits for the page on screen")

        server.set("/view/Lib/Series/v1", .image(Self.page))
        done = await eventually { asked()[1] == 1 }
        XCTAssertTrue(done, "the page is up: the next volume is asked about")
        await settle()
        XCTAssertEqual(asked(), [1, 1, 0])

        session.goToNextChapter()
        XCTAssertEqual(session.chapterTitle, "v2")
        await settle()
        XCTAssertEqual(asked(), [1, 1, 0], "its page is still on the way")
        server.set("/view/Lib/Series/v2", .image(Self.page))
        done = await eventually { asked()[2] == 1 }
        XCTAssertTrue(done)
        await settle()
        XCTAssertEqual(asked(), [1, 1, 1], "each volume once until the book is closed")

        for book in ["Lib/Series/v1", "Lib/Series/v2", "Lib/Series/v3"] {
            let query = server.previewRequests(book).first?.url?.query ?? ""
            XCTAssertTrue(query.split(separator: "&").contains("wait=25000"), "\(book): \(query)")
        }
    }

    /// The facts of the volume before are here for the size of its pages. Its
    /// previews are asked for only once it is read, or comes next.
    func testTheVolumeBeforeIsNotAskedForPreviews() async throws {
        let server = series()
        server.set("/view/Lib/Series", .image(Self.page))
        let names = ["Lib/Series/v1", "Lib/Series/v2", "Lib/Series/v3"]
        for (opened, before) in [(1, 0), (2, 1)] {
            let app = launch(server)
            let earlier = names.map { server.previewRequests($0).count }
            func asked() -> [Int] {
                zip(names, earlier).map { server.previewRequests($0).count - $1 }
            }
            let (session, _) = try await app.openReader(names[opened])
            XCTAssertEqual(session.work?.chapters.count, 3)
            let isThere = await eventually { app.facts.facts(for: names[before]) != nil }
            XCTAssertTrue(isThere, "nobody asked about \(names[before])")
            await settle()
            XCTAssertEqual(asked(), opened == 1 ? [0, 1, 1] : [0, 0, 1], names[opened])

            // Back into it, or so far back that it comes next.
            session.goTo(page: 0, animated: false)
            XCTAssertEqual(session.chapterTitle, "v1")
            let areAsked = await eventually { asked() == [1, 1, 1] }
            XCTAssertTrue(areAsked, "\(names[opened]): \(asked())")
            await settle()
            XCTAssertEqual(asked(), [1, 1, 1], names[opened])
            app.end()
            // The next one finds nothing on the device.
            try? FileManager.default.removeItem(at: device)
            device = PreviewHarness.makeDevice()
        }
    }

    // MARK: - Asking again

    func testWaitsWhileTheServerMakesThem() async throws {
        let server = PreviewServer([.init("Book", pages: 2), .init("Busy", pages: 2)])
        server.start()
        let pack = PreviewServer.pack(of: server.volumes[0])
        let app = launch(server)
        await app.keepFacts("Book", "Busy")

        server.answerPreviews { _, asked in
            asked <= 2 ? Self.empty(202, ["Retry-After": "2"])
                : .init(status: 200, body: pack, headers: ["ETag": "\"one\""])
        }
        app.previews.open("Book")
        for request in 1...2 {
            let waits = await eventually { app.clock.asked.count == request && app.clock.sleeping == 1 }
            XCTAssertTrue(waits)
            XCTAssertEqual(server.previewRequests("Book").count, request)
            app.clock.advance(by: 2)
        }
        let arrived = await eventually { app.keptPack("Book") != nil }
        XCTAssertTrue(arrived)
        await settle()
        XCTAssertEqual(app.clock.asked, [2, 2])
        XCTAssertEqual(server.previewRequests("Book").count, 3)
        app.previews.close("Book")

        // Nobody there, or too busy: `Retry-After` belongs to the 202.
        let failures: [Int?] = [nil, 429, 500, 503, nil, 500, 429]   // nil: no answer
        func arm(_ failure: Int?) {
            StubURLProtocol.failWith = failure == nil ? .timedOut : nil
            server.answerPreviews { _, _ in Self.empty(failure ?? 500, ["Retry-After": "7"]) }
        }
        arm(failures[0])
        app.previews.open("Busy")
        var expected: [TimeInterval] = [2, 2]
        for (i, pause) in [1, 2, 4, 8, 16, 30, 30].enumerated() {
            expected.append(TimeInterval(pause))
            let waits = await eventually {
                app.clock.asked.count == expected.count && app.clock.sleeping == 1
            }
            XCTAssertTrue(waits, "after failure \(i + 1)")
            XCTAssertEqual(app.clock.asked, expected)
            XCTAssertEqual(server.previewRequests("Busy").count, i + 1)
            guard i + 1 < failures.count else { break }
            arm(failures[i + 1])
            app.clock.advance(by: TimeInterval(pause))
        }
        app.previews.close("Busy")
        let woken = await eventually { app.clock.sleeping == 0 }
        XCTAssertTrue(woken, "closing the book ends the wait")
    }

    func testTheServerSaysHowLongToWait() async throws {
        let server = PreviewServer([.init("Book", pages: 2)])
        server.start()
        let pack = PreviewServer.pack(of: server.volumes[0])
        let app = launch(server)
        await app.keepFacts("Book")
        let waits = [5, 3]
        server.answerPreviews { _, asked in
            asked <= waits.count ? Self.empty(202, ["Retry-After": "\(waits[asked - 1])"])
                : .init(status: 200, body: pack)
        }
        app.previews.open("Book")
        for (i, wait) in waits.enumerated() {
            let sleeping = await eventually {
                app.clock.asked.count == i + 1 && app.clock.sleeping == 1
            }
            XCTAssertTrue(sleeping)
            app.clock.advance(by: TimeInterval(wait) - 0.5)
            await settle(0.1)
            XCTAssertEqual(server.previewRequests("Book").count, i + 1, "asked too early")
            app.clock.advance(by: 0.5)
        }
        let arrived = await eventually { app.keptPack("Book") != nil }
        XCTAssertTrue(arrived)
        XCTAssertEqual(app.clock.asked, [5, 3])
        app.previews.close("Book")
    }

    func testARefusedVolumeIsAskedOnce() async throws {
        for status in [400, 401, 403, 404] {
            let server = series()
            server.set("/view", .image(Self.page))
            server.answerPreviews { _, _ in Self.empty(status) }
            let app = launch(server)
            let (session, _) = try await app.openReader("Lib/Series/v1")
            var done = await eventually { server.previewRequests("Lib/Series/v1").count == 1 }
            XCTAssertTrue(done, "\(status)")
            // There and back, and there again.
            for chapter in ["v2", "v1", "v2"] {
                if chapter == "v1" { session.goToPreviousChapter() } else { session.goToNextChapter() }
                XCTAssertEqual(session.chapterTitle, chapter)
                done = await eventually { server.previewRequests("Lib/Series/v2").count >= 1 }
                XCTAssertTrue(done, "\(status)")
                await settle(0.1)
            }
            XCTAssertEqual(server.previewRequests("Lib/Series/v1").count, 1, "\(status)")
            XCTAssertEqual(server.previewRequests("Lib/Series/v2").count, 1, "\(status)")
            XCTAssertEqual(app.clock.asked, [], "\(status) is an answer: nothing to wait for")
            app.end()
        }

        // Closed while the server is still making them.
        let server = series()
        server.answerPreviews { _, _ in Self.empty(202, ["Retry-After": "2"]) }
        let app = launch(server)
        let (session, _) = try await app.openReader("Lib/Series/v1")
        let waits = await eventually { app.clock.sleeping == 1 }
        XCTAssertTrue(waits)
        session.close()
        let woken = await eventually { app.clock.sleeping == 0 }
        XCTAssertTrue(woken, "the wait outlived the book")
        app.clock.advance(by: 60)
        await settle()
        XCTAssertEqual(server.previewRequests("Lib/Series/v1").count, 1)
    }

    // MARK: - The copy on the device

    func testAKeptPackIsUsedAtOnceAndChecked() async throws {
        let server = PreviewServer([.init("Book", pages: 3)])
        server.start()
        let first = PreviewServer.pack(of: server.volumes[0])
        let second = PreviewServer.pack(of: server.volumes[0], shift: 4)
        let earlier = launch(server)
        await earlier.keepFacts("Book")
        await earlier.keepPack("Book")
        XCTAssertEqual(earlier.keptPack("Book")?.data, first)

        /// The next launch: page 1's picture must come from the kept copy
        /// while the server's answer is held back, then the answer comes.
        /// It is asked about once, whatever the answer.
        func read(answer: Response, ifNoneMatch: String, kept: Int) async -> PreviewHarness {
            let gate = AsyncGate()
            server.answerPreviews { _, _ in
                await gate.wait()
                return answer
            }
            let before = server.previewRequests("Book").count
            let app = launch(server)
            app.previews.open("Book")
            app.previews.prepare([.init(leaf: "Book", name: "p00.jpg")])
            let shown = await eventually {
                app.previews.image(ofLeaf: "Book", name: "p00.jpg") != nil
            }
            XCTAssertTrue(shown, "waited for the server with a copy at hand")
            XCTAssertColor(app, TestPicture.color(kept))
            let sent = await eventually { server.previewRequests("Book").count == before + 1 }
            XCTAssertTrue(sent)
            XCTAssertEqual(server.previewRequests("Book").last?
                .value(forHTTPHeaderField: "If-None-Match"), ifNoneMatch)
            gate.resume()
            await settle()
            XCTAssertEqual(server.previewRequests("Book").count, before + 1,
                           "asked again after \(answer.status)")
            return app
        }

        var app = await read(answer: Self.empty(304), ifNoneMatch: "\"one\"", kept: 0)
        await settle()
        XCTAssertEqual(app.keptPack("Book")?.data, first)
        XCTAssertEqual(app.keptPack("Book")?.etag, "\"one\"")
        XCTAssertColor(app, TestPicture.color(0))
        app.previews.close("Book")

        app = await read(answer: .init(status: 200, body: second, headers: ["ETag": "\"two\""]),
                         ifNoneMatch: "\"one\"", kept: 0)
        let replaced = await eventually { self.colorIs(TestPicture.color(4), in: app) }
        XCTAssertTrue(replaced, "the new pictures are used without reopening")
        XCTAssertEqual(app.keptPack("Book")?.data, second)
        XCTAssertEqual(app.keptPack("Book")?.etag, "\"two\"")
        app.previews.close("Book")

        app = await read(answer: .init(status: 200, body: second.dropLast(1),
                                       headers: ["ETag": "\"three\""]),
                         ifNoneMatch: "\"two\"", kept: 4)
        await settle()
        XCTAssertEqual(app.keptPack("Book")?.data, second, "a broken pack replaced the kept one")
        XCTAssertEqual(app.keptPack("Book")?.etag, "\"two\"")
        XCTAssertColor(app, TestPicture.color(4))
        XCTAssertEqual(app.clock.asked, [])
        app.previews.close("Book")
    }

    private func colorIs(_ color: TestPicture.RGB, in app: PreviewHarness) -> Bool {
        guard let shown = TestPicture.middle(
            of: app.previews.image(ofLeaf: "Book", name: "p00.jpg")) else { return false }
        return zip(shown, color).allSatisfy { abs($0 - $1) <= 3 }
    }

    private func XCTAssertColor(_ app: PreviewHarness, _ color: TestPicture.RGB,
                                line: UInt = #line) {
        XCTAssertTrue(colorIs(color, in: app), "not the picture in \(color)", line: line)
    }

    /// More pages on screen than are kept decoded, all of them wanted before
    /// the pack is there: a page list on a large iPad.
    func testEveryPageOfALongListGetsItsPicture() async throws {
        let server = PreviewServer([.init("Book", pages: 90)])
        server.start()
        let small = TestPicture.jpeg([90, 90, 90], size: CGSize(width: 24, height: 35))
        let pack = TestPicture.pack(Array(repeating: small, count: 90))
        let gate = AsyncGate()
        server.answerPreviews { _, _ in
            await gate.wait()
            return .init(status: 200, body: pack)
        }
        let app = launch(server)
        await app.keepFacts("Book")
        func page(_ n: Int) -> PreviewStore.Page { .init(leaf: "Book", name: PreviewServer.name(n)) }
        func isReady(_ n: Int) -> Bool {
            app.previews.image(ofLeaf: "Book", name: PreviewServer.name(n)) != nil
        }
        app.previews.open("Book")
        app.previews.prepare((0..<5).map(page))
        // Scrolled through, then 64 at once.
        for n in 5..<20 { app.previews.show(page(n)) }
        for n in 5..<20 { app.previews.hide(page(n)) }
        for n in 20..<84 { app.previews.show(page(n)) }

        var seen: Set<Int> = []
        var changes = 0
        let watch = app.previews.changes.sink {
            changes += 1
            seen.formUnion((0..<90).filter(isReady))
        }
        gate.resume()
        let all = Set(0..<5).union(20..<84)
        let done = await eventually { seen.isSuperset(of: all) }
        XCTAssertTrue(done, "never made: \(all.subtracting(seen).sorted())")
        XCTAssertEqual(seen, all, "made for pages nobody looks at")
        await settle()
        XCTAssertLessThanOrEqual((0..<90).filter(isReady).count, PreviewStore.maxDecoded)
        let settled = changes
        await settle()
        XCTAssertEqual(changes, settled, "pictures push each other out for ever")

        // The reader's own pages come back when it asks for them again.
        app.previews.prepare((0..<5).map(page))
        let back = await eventually { (0..<5).allSatisfy(isReady) }
        XCTAssertTrue(back)
        watch.cancel()
        app.previews.close("Book")
    }

    // MARK: - Accounts and clearing

    func testPicturesStayWithTheirAccount() async throws {
        let server = PreviewServer([.init("Book", pages: 2)])
        server.start()
        let mine = PreviewServer.pack(of: server.volumes[0])
        let theirs = PreviewServer.pack(of: server.volumes[0], shift: 4)
        let app = launch(server)
        let first = app.scope, second = app.scope + "-b"
        // Both know the volume, so nothing but the account tells them apart.
        app.scope = second
        await app.keepFacts("Book")
        app.scope = first
        await app.keepFacts("Book")

        app.previews.open("Book")
        app.previews.prepare([.init(leaf: "Book", name: "p00.jpg")])
        let shown = await eventually { self.colorIs(TestPicture.color(0), in: app) }
        XCTAssertTrue(shown)
        XCTAssertGreaterThan(app.previews.bytes(of: "Book"), 0)

        let gate = AsyncGate()
        server.answerPreviews { _, _ in
            await gate.wait()
            return .init(status: 200, body: theirs, headers: ["ETag": "\"two\""])
        }
        app.scope = second
        XCTAssertNil(app.previews.image(ofLeaf: "Book", name: "p00.jpg"))
        XCTAssertEqual(app.previews.bytes(of: "Book"), 0)
        let asked = await eventually { server.previewRequests("Book").count == 2 }
        XCTAssertTrue(asked, "the book is still open: the new account asks for itself")
        XCTAssertNil(server.previewRequests("Book").last?
            .value(forHTTPHeaderField: "If-None-Match"))
        await settle()
        XCTAssertNil(app.previews.image(ofLeaf: "Book", name: "p00.jpg"))
        gate.resume()
        let own = await eventually { self.colorIs(TestPicture.color(4), in: app) }
        XCTAssertTrue(own)
        XCTAssertEqual(app.keptPack("Book")?.data, theirs)
        app.scope = first
        XCTAssertEqual(app.keptPack("Book")?.data, mine)
        app.previews.close("Book")
    }

    /// Also when nobody has told the store about the switch yet.
    func testAPackForTheOldAccountIsDropped() async throws {
        let server = PreviewServer([.init("Book", pages: 2)])
        server.start()
        let pack = PreviewServer.pack(of: server.volumes[0])
        let app = launch(server)
        await app.keepFacts("Book")
        let first = app.scope
        let gate = AsyncGate()
        server.answerPreviews { _, _ in
            await gate.wait()
            return .init(status: 200, body: pack)
        }
        app.previews.open("Book")
        app.previews.prepare([.init(leaf: "Book", name: "p00.jpg")])
        let asked = await eventually { server.previewRequests("Book").count == 1 }
        XCTAssertTrue(asked)
        app.scope = first + "-b"
        gate.resume()
        await settle()
        XCTAssertNil(app.keptPack("Book"))
        XCTAssertNil(app.previews.image(ofLeaf: "Book", name: "p00.jpg"))
        app.scope = first
        XCTAssertNil(app.keptPack("Book"))
        app.previews.close("Book")
    }

    func testAClearedCacheStaysCleared() async throws {
        let server = PreviewServer([.init("Book", pages: 2)])
        server.start()
        let pack = PreviewServer.pack(of: server.volumes[0])
        let app = launch(server)
        await app.keepFacts("Book")
        let gate = AsyncGate()
        server.answerPreviews { _, _ in
            await gate.wait()
            return .init(status: 200, body: pack)
        }
        app.previews.open("Book")
        app.previews.prepare([.init(leaf: "Book", name: "p00.jpg")])
        let asked = await eventually { server.previewRequests("Book").count == 1 }
        XCTAssertTrue(asked)
        await app.pipeline.clearDiskCache()
        gate.resume()
        let shown = await eventually { self.colorIs(TestPicture.color(0), in: app) }
        XCTAssertTrue(shown, "the open book still gets its pictures")
        await settle()
        XCTAssertNil(app.keptPack("Book"), "the answer came back into the cleared cache")
        XCTAssertEqual(app.previews.bytes(of: "Book"), 0)
        let used = await app.pipeline.diskUsageBytes()
        XCTAssertEqual(used, 0)
        app.previews.close("Book")
    }

    func testPacksCountAsImageCache() async throws {
        let server = PreviewServer([.init("Book", pages: 3)])
        server.start()
        let app = launch(server)
        await app.keepFacts("Book")
        let before = await app.pipeline.diskUsageBytes()
        XCTAssertEqual(before, 0)
        XCTAssertEqual(app.previews.bytes(of: "Book"), 0)

        await app.keepPack("Book")
        let file = ImageDiskCache(root: app.pipeline.diskRoot, scope: app.scope)
            .fileURL(for: app.api.bookPreviewsURL(path: "Book"))
        let allocated = try XCTUnwrap(file.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
            .totalFileAllocatedSize)
        XCTAssertGreaterThan(allocated, 0)
        let used = await app.pipeline.diskUsageBytes()
        XCTAssertEqual(used, Int64(allocated))

        await app.pipeline.clearDiskCache()
        let after = await app.pipeline.diskUsageBytes()
        XCTAssertEqual(after, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(app.previews.bytes(of: "Book"), 0)
    }

    func testAPackLeavesWithItsVolume() async throws {
        let server = PreviewServer([
            .init("One", pages: 2), .init("Two", pages: 3),
            .init("Long", chapters: [("Long/ch1", 2), ("Long/ch2", 2)]),
            .init("Read", pages: 2),
        ])
        server.start()
        let app = launch(server)
        app.previews.follow(app.offline)
        let size = Dictionary(uniqueKeysWithValues: server.volumes.map {
            ($0.path, Int64(PreviewServer.pack(of: $0).count))
        })
        for book in ["One", "Two", "Long", "Read"] {
            await app.keepFacts(book)
            await app.keepPack(book)
            XCTAssertEqual(app.previews.bytes(of: book), size[book], book)
        }
        for leaf in ["One", "Two", "Long/ch1", "Long/ch2"] {
            app.offline.testPut(.init(folder: leaf, pageCount: 2, cachedCount: 2, bytes: 1,
                                      names: ["p00.jpg", "p01.jpg"], addedAt: 1, lastReadAt: 1))
        }

        app.offline.delete(path: "One", leaves: ["One"])
        let gone = await eventually { app.previews.bytes(of: "One") == 0 }
        XCTAssertTrue(gone)
        XCTAssertNil(app.keptPack("One"))
        XCTAssertEqual(app.previews.bytes(of: "Two"), size["Two"])

        app.offline.delete(path: "Long/ch1", leaves: ["Long/ch1"])
        XCTAssertNil(app.offline.records["Long/ch1"])
        await settle()
        XCTAssertEqual(app.previews.bytes(of: "Long"), size["Long"], "ch2 is still downloaded")
        app.offline.delete(path: "Long/ch2", leaves: ["Long/ch2"])
        let bothGone = await eventually { app.previews.bytes(of: "Long") == 0 }
        XCTAssertTrue(bothGone)
        XCTAssertNil(app.keptPack("Long"))

        // Never downloaded: deleting it removes nothing of its previews.
        app.offline.delete(path: "Read", leaves: ["Read"])
        await settle()
        XCTAssertEqual(app.previews.bytes(of: "Read"), size["Read"])
        XCTAssertEqual(app.previews.bytes(of: "Two"), size["Two"])
    }

    /// The app itself, with the stores as it puts them together.
    func testTheAppDropsThePackWithTheDownload() async throws {
        let server = PreviewServer([.init("One", pages: 2)])
        server.start()
        let host = "previews-\(UUID().uuidString.prefix(8).lowercased()).test"
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "serverURL")
        let scope = AppModel.imageScope(baseURL: URL(string: "https://\(host)"), email: nil)
        addTeardownBlock { @MainActor in
            defaults.removeObject(forKey: "serverURL")
            ImagePipeline.shared.reset()
            let fm = FileManager.default
            let downloads = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("BookqOffline")
            let left = (try? fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)) ?? []
            for item in left.filter({ $0.lastPathComponent.contains(host) }) + [
                BookFactsStore.defaultRoot.appendingPathComponent(ScopedFiles.name(scope)),
                ImageDiskCache(root: ImagePipeline.shared.diskRoot, scope: scope).directory,
            ] { try? fm.removeItem(at: item) }
        }
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [StubURLProtocol.self]
        let model = AppModel(network: network)
        model.config.serverURLString = "https://\(host)"
        model.configureAPI()

        let reader = ReaderSession.Dependencies(model: model)
        XCTAssertTrue(reader.bookFacts === model.bookFacts)
        XCTAssertTrue(reader.previews === model.previews)

        model.bookFacts.open("One", onScreen: true)
        model.previews.open("One")
        let kept = await eventually { model.previews.bytes(of: "One") > 0 }
        XCTAssertTrue(kept)
        model.previews.close("One")
        model.bookFacts.close("One")

        model.offline.testPut(.init(folder: "One", pageCount: 2, cachedCount: 2, bytes: 1,
                                    names: ["p00.jpg", "p01.jpg"], addedAt: 1, lastReadAt: 1))
        model.offline.delete(path: "One", leaves: ["One"])
        let gone = await eventually { model.previews.bytes(of: "One") == 0 }
        XCTAssertTrue(gone)
    }
}
