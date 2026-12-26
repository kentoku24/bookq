import BookqCore
import os
import XCTest
@testable import Bookq

/// How fetching goes on after the app has left the screen, with transfers
/// and a clock that do what the test says.
@MainActor
final class CourierTests: XCTestCase {
    private var harnesses: [KeepingHarness] = []

    override func setUp() async throws { StubURLProtocol.reset() }

    override func tearDown() async throws {
        for harness in harnesses { harness.end() }
        harnesses = []
        StubURLProtocol.reset()
    }

    private func device(_ volumes: [(path: String, pages: Int)],
                        like other: KeepingHarness? = nil) -> KeepingHarness {
        StubURLProtocol.requests = []
        let harness = KeepingHarness(volumes, like: other)
        harnesses.append(harness)
        return harness
    }

    /// `book` is wanted and `saved` of its pages are here; the line costs
    /// something, so the app itself fetches none.
    private func waiting(pages: Int, saved: Int = 0) async throws -> KeepingHarness {
        let harness = device([(path: "book", pages: pages)])
        harness.device.isExpensive = true
        harness.read("book", of: pages, at: 1000)
        harness.showEverything()
        if saved > 0 { try harness.save("book", saved, of: pages, automatic: true) }
        await harness.library.load()
        let isPlanned = await eventually { harness.keeper.targets == ["book"] }
        XCTAssertTrue(isPlanned)
        await settle(0.1)
        XCTAssertEqual(harness.hits("book"), 0)
        return harness
    }

    /// The app leaves the screen, and does all it can before it is stopped.
    private func leave(_ harness: KeepingHarness) async {
        harness.courier.leave()
        let isOver = await eventually(within: 20) { !harness.time.isRunning }
        XCTAssertTrue(isOver, "it never gave the time back")
    }

    // MARK: - Leaving

    func testTheTimeLeftIsUsedBeforeHandingOver() async throws {
        let volumes = [(path: "book", pages: 6)]
        let harness = device(volumes)
        let first = AsyncGate(), time = harness.time
        KeepingHarness.serve(volumes, hold: { page in
            if page == "book/p0.jpg" { await first.wait() }
            await MainActor.run { time.left -= 5 }
        })
        harness.read("book", of: 6, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let isUnderway = await eventually { harness.hits("book") == 1 }
        XCTAssertTrue(isUnderway)
        harness.courier.leave()
        XCTAssertTrue(harness.time.isRunning)
        first.resume()
        let isOver = await eventually { !harness.time.isRunning }
        XCTAssertTrue(isOver)
        XCTAssertEqual(harness.time.left, 8)
        XCTAssertEqual(harness.hits("book"), 4)
        XCTAssertEqual(harness.offline.records["book"]?.cachedCount, 4)
        XCTAssertEqual(harness.transfers.pages, ["book/p4.jpg", "book/p5.jpg"])
    }

    func testOnlyMissingPagesAreHandedOver() async throws {
        func lines(_ harness: KeepingHarness) -> [Bool] {
            harness.transfers.all.flatMap {
                [$0.request.allowsExpensiveNetworkAccess, $0.request.allowsConstrainedNetworkAccess]
            }
        }
        for (free, pages) in [(10_000_000_000, ["book/p2.jpg", "book/p3.jpg", "book/p4.jpg"]),
                              (1_000_800_000, ["book/p2.jpg", "book/p3.jpg"]),
                              (900_000_000, [])] as [(Int64, [String])] {
            let harness = try await waiting(pages: 5, saved: 2)
            harness.device.free = free
            await leave(harness)
            XCTAssertEqual(harness.transfers.pages, pages, "\(free) free")
            XCTAssertEqual(lines(harness), pages.flatMap { _ in [false, false] })
        }

        let large = try await waiting(pages: 3_001)
        await leave(large)
        XCTAssertEqual(large.transfers.all.count, 3_000)

        // Not more than the volumes may take: nobody can stop the transfers.
        let tight = try await waiting(pages: 5, saved: 2)
        tight.limit = 20 + 2 * AutoKeepPolicy.bytesPerPage
        await leave(tight)
        XCTAssertEqual(tight.transfers.pages, ["book/p2.jpg", "book/p3.jpg"])

        // A download of the user's, stopped after two of its pages.
        for (free, pages) in [(10_000_000_000, ["mine/p2.jpg", "mine/p3.jpg", "mine/p4.jpg"]),
                              (1_000_800_000, ["mine/p2.jpg", "mine/p3.jpg"])] as [(Int64, [String])] {
            let harness = try await leavingWhileDownloading(pages: 5, free: free)
            XCTAssertEqual(harness.transfers.pages, pages, "\(free) free")
            XCTAssertEqual(lines(harness), pages.flatMap { _ in [true, true] })
            XCTAssertEqual(harness.offline.records["mine"]?.cachedCount, 2)
            XCTAssertEqual(harness.offline.records["mine"]?.isAutomatic, false)
        }
        // Two of the user's and three automatic ones, with space for two.
        let both = try await leavingWhileDownloading(pages: 4, free: 1_000_800_000, wanted: true)
        XCTAssertEqual(both.keeper.unfinished().volumes.map(\.leaf), ["book"])
        XCTAssertEqual(both.transfers.pages, ["mine/p2.jpg", "mine/p3.jpg"])
        let plenty = try await leavingWhileDownloading(pages: 4, free: 10_000_000_000, wanted: true)
        XCTAssertEqual(plenty.transfers.pages, ["mine/p2.jpg", "mine/p3.jpg",
                                                "book/p2.jpg", "book/p3.jpg", "book/p4.jpg"])
    }

    /// The app left while `mine` was downloaded, two pages in. `wanted`: the
    /// device also keeps two of the five pages of `book`.
    private func leavingWhileDownloading(pages: Int, free: Int64,
                                         wanted: Bool = false) async throws -> KeepingHarness {
        let volumes = [(path: "book", pages: 5), (path: "mine", pages: pages)]
        let harness = device(volumes)
        let second = AsyncGate()
        KeepingHarness.serve(volumes, hold: { if $0 == "mine/p1.jpg" { await second.wait() } })
        harness.device.free = free
        harness.device.isExpensive = true
        if wanted {
            harness.read("book", of: 5, at: 1000)
            harness.showEverything()
            try harness.save("book", 2, of: 5, automatic: true)
        }
        await harness.library.load()
        harness.offline.download(path: "mine", leaves: ["mine"])
        let isUnderway = await eventually { harness.hits("mine", "p1") == 1 }
        XCTAssertTrue(isUnderway)
        harness.time.left = 8
        harness.courier.leave()
        second.resume()
        let isOver = await eventually { !harness.time.isRunning }
        XCTAssertTrue(isOver)
        XCTAssertEqual(harness.hits("mine"), 2)
        XCTAssertEqual(harness.offline.downloading.count, 1, "it goes on when the app is back")
        return harness
    }

    // MARK: - What arrives

    func testAnArrivalBecomesAPageAndACount() async throws {
        let harness = try await waiting(pages: 5, saved: 2)
        await leave(harness)
        XCTAssertEqual(harness.transfers.all.count, 3)
        try harness.transfers.end(0, status: 200, bytes: 7)
        try harness.transfers.end(1, status: 404, bytes: 9)
        try harness.transfers.end(2, status: 200, bytes: 0)
        XCTAssertEqual(harness.files("book"), ["p0.jpg", "p1.jpg", "p2.jpg"])
        XCTAssertEqual(harness.offline.records["book"]?.cachedCount, 3)
        XCTAssertEqual(harness.offline.records["book"]?.bytes, 27)
        XCTAssertEqual(harness.offline.records["book"]?.isAutomatic, true)
        // The same page once more is not one more.
        try harness.transfers.end(0, status: 200, bytes: 7)
        XCTAssertEqual(harness.offline.records["book"]?.cachedCount, 3)
        XCTAssertEqual(harness.offline.records["book"]?.bytes, 27)
    }

    func testTheNextLaunchTakesInWhatArrived() async throws {
        let volumes = [(path: "book", pages: 3)]
        let gone = try await waiting(pages: 3)
        await leave(gone)
        let notes = gone.transfers.all.map(\.note)
        XCTAssertEqual(notes.count, 3)
        XCTAssertNil(gone.offline.records["book"], "no page of it was here")

        let next = device(volumes, like: gone)
        XCTAssertNil(next.offline.records["book"])
        let records = next.offline.directory.appendingPathComponent(OfflineStore.recordsFile)
        var replies: [Int] = []
        next.courier.woken {
            let kept = (try? Data(contentsOf: records))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let book = (kept?["records"] as? [String: Any])?["book"] as? [String: Any]
            replies.append(book?["cachedCount"] as? Int ?? 0)
        }
        for note in notes { try StubTransfers.end(note, status: 200, for: next.transfers.receiver) }
        XCTAssertEqual(replies, [])
        next.transfers.receiver?.transfersDelivered()
        XCTAssertEqual(replies, [3], "after the records were written")
        next.transfers.receiver?.transfersDelivered()
        XCTAssertEqual(replies, [3], "once only")

        let scope = next.scope
        let store = OfflineStore(apiProvider: { nil }, scopeProvider: { scope },
                                 root: next.folder.appendingPathComponent("offline"))
        XCTAssertTrue(store.isFullyDownloaded(leaf: "book"))
        XCTAssertEqual(store.downloadedNames(leaf: "book"), KeepingHarness.names(3))
        XCTAssertEqual(store.records["book"]?.isAutomatic, true)
    }

    /// The system can end the app while the user's download is with the
    /// transfers. The next launch calls those off, so it must go on itself.
    func testADownloadGoesOnInTheNextLaunch() async throws {
        let gone = try await leavingWhileDownloading(pages: 4, free: 10_000_000_000)
        let next = device([(path: "book", pages: 5), (path: "mine", pages: 4)], like: gone)
        XCTAssertEqual(next.offline.records["mine"]?.cachedCount, 2)
        next.courier.comeForward()
        let isThere = await eventually { next.isWhole("mine") && next.offline.downloading.isEmpty }
        XCTAssertTrue(isThere)
        XCTAssertEqual(next.hits("mine"), 2)
        XCTAssertEqual(next.offline.records["mine"]?.isAutomatic, false)
        // It is not begun again each time.
        next.offline.delete(path: "mine", leaves: ["mine"])
        next.courier.leave()
        next.courier.comeForward()
        await settle()
        XCTAssertNil(next.offline.records["mine"])
        XCTAssertEqual(next.hits("mine"), 2)
    }

    // MARK: - Coming back

    func testComingBackTakesOver() async throws {
        let harness = try await waiting(pages: 6)
        let transfers = harness.transfers, courier = harness.courier
        transfers.onStart = { count in
            guard count == 3 else { return }
            // One page is here already, and the app is opened.
            try? transfers.end(0, status: 200)
            harness.device.isExpensive = false
            courier.comeForward()
        }
        harness.courier.leave()
        let isThere = await eventually { harness.isWhole("book") }
        XCTAssertTrue(isThere)
        await settle()
        XCTAssertEqual(transfers.all.count, 3, "nothing is handed over any more")
        XCTAssertEqual(transfers.all.map(\.isCancelled), [false, true, true])
        XCTAssertEqual(harness.hits("book", "p0"), 0)
        XCTAssertEqual(harness.hits("book"), 5)
        XCTAssertEqual(harness.offline.records["book"]?.cachedCount, 6)
    }

    /// The user's download waits while the app is away and goes on with what
    /// arrived meanwhile.
    func testADownloadGoesOnWithWhatArrived() async throws {
        let harness = try await leavingWhileDownloading(pages: 5, free: 10_000_000_000)
        try harness.transfers.end(1, status: 200)
        XCTAssertEqual(harness.offline.records["mine"]?.cachedCount, 3)
        harness.courier.comeForward()
        let isOver = await eventually { harness.offline.downloading.isEmpty }
        XCTAssertTrue(isOver)
        XCTAssertTrue(harness.isWhole("mine"))
        XCTAssertEqual(harness.hits("mine", "p3"), 0)
        XCTAssertEqual(harness.hits("mine"), 4)
        XCTAssertEqual(harness.offline.buttonState("mine", leaves: ["mine"]), .complete)
    }

    func testUnauthorizedStopsEverything() async throws {
        let harness = try await waiting(pages: 4)
        await leave(harness)
        XCTAssertEqual(harness.transfers.all.count, 4)
        try harness.transfers.end(1, status: 401)
        let isCalledOff = await eventually { harness.transfers.cancelled == 3 }
        XCTAssertTrue(isCalledOff)
        harness.transfers.receiver?.transfersDelivered()
        harness.keeper.replan()
        await settle()
        XCTAssertEqual(harness.transfers.all.count, 4)
        XCTAssertEqual(harness.hits("book"), 0)

        harness.device.isExpensive = false
        harness.courier.comeForward()
        let isThere = await eventually { harness.isWhole("book") }
        XCTAssertTrue(isThere)
        await settle()
        XCTAssertEqual(harness.hits("book"), 4, "each page once")
        XCTAssertEqual(harness.transfers.all.count, 4)
    }

    // MARK: - The account goes

    func testSigningOutDropsLateArrivals() async throws {
        for goes in ["sign-out", "server switch", "expiry"] {
            let (model, transfers) = try await appWithTransfers()
            let before = Self.offlineFiles()
            switch goes {
            case "sign-out": model.logout()
            case "expiry":
                model.auth.logout()
                model.auth.onSessionExpired?()
            default:
                model.config.serverURLString = "http://127.0.0.1:19"
                model.serverURLChanged()
            }
            let isCalledOff = await eventually { transfers.cancelled == 2 }
            XCTAssertTrue(isCalledOff, goes)
            func arrive(_ i: Int, _ when: String) throws {
                try transfers.end(i, status: 200)
                XCTAssertEqual(Self.offlineFiles(), before, "\(goes), \(when)")
                XCTAssertEqual(model.offline.records.count, 0, "\(goes), \(when)")
            }
            try arrive(0, "signed out")
            // The same reader is back before the other page arrives.
            model.config.serverURLString = Self.server
            model.auth.testSeed(Self.pair, origin: model.config.baseURL)
            model.didLogin()
            XCTAssertEqual(model.offline.scope, "127.0.0.1|\(Self.me)")
            try arrive(1, "signed in again")
        }
    }

    private static let server = "http://127.0.0.1:9"
    private static let me = "courier@bookq.test"

    private static var pair: TokenPair {
        let payload = Data(#"{"sub":"\#(me)","name":"T","exp":4102444800}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        return TokenPair(.init(access_token: "e30.\(payload).sig", token_type: "Bearer",
                               expires_in: 3600, refresh_token: ""))
    }

    /// Every page any account has saved.
    private static func offlineFiles() -> Set<String> {
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BookqOffline")
        return Set((FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".jpg") })
    }

    /// The app away from the screen, both pages of the book it wants handed
    /// to the system.
    private func appWithTransfers() async throws -> (AppModel, StubTransfers) {
        let volumes = [(path: "book", pages: 2)]
        KeepingHarness.serve(volumes)
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [StubURLProtocol.self]
        let hidden = FileManager.default.temporaryDirectory
            .appendingPathComponent("courier-\(UUID().uuidString)")
        let device = StubDevice(), transfers = StubTransfers()
        device.isExpensive = true
        UserDefaults.standard.removeObject(forKey: "serverURL")
        let scope = "127.0.0.1|\(Self.me)"
        // A run that was cut short leaves its pages: they would not be asked
        // for again.
        let folder = OfflineStore(apiProvider: { nil }, scopeProvider: { scope }).directory
        try? FileManager.default.removeItem(at: folder)
        let model = AppModel(network: network, visibilityCache: hidden, device: device,
                             transfers: transfers)
        model.config.serverURLString = Self.server
        addTeardownBlock { @MainActor in
            model.autoKeeper?.stop()
            model.auth.logout()
            for key in ["serverURL", ReadingProgressStore.storageKey(scope: scope)] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            try? FileManager.default.removeItem(at: hidden)
            try? FileManager.default.removeItem(at: folder)
            LibraryStore.removeSnapshot(host: "127.0.0.1")
        }
        model.auth.testSeed(Self.pair, origin: model.config.baseURL)
        ReadingProgressStore(scopeProvider: { scope }).mergeRemote(path: "book", page: 0, total: 2, ts: 1000)
        model.visibility.testApply(owner: "o", revision: 1, roots: [])
        model.configureAPI()
        await model.boot()
        model.online.reportSuccess()
        await model.library?.load()
        let isPlanned = await eventually { model.autoKeeper?.targets == ["book"] }
        XCTAssertTrue(isPlanned)
        XCTAssertEqual(model.phase, .ready)
        model.courier?.leave()
        let isSent = await eventually { transfers.all.count == 2 }
        XCTAssertTrue(isSent)
        return (model, transfers)
    }
}
