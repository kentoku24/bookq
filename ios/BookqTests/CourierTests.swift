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
                        like other: KeepingHarness? = nil,
                        isOnScreen: Bool = true) -> KeepingHarness {
        StubURLProtocol.requests = []
        let harness = KeepingHarness(volumes, like: other, isOnScreen: isOnScreen)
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

    /// What nobody wants any more would give way in the app, so it does not
    /// keep the wanted pages from being handed over.
    func testWhatMayGiveWayMakesRoomForWhatArrives() async throws {
        let harness = try await waiting(pages: 5, saved: 2)
        try harness.save("old", 1, of: 1, bytes: 2_000_000, automatic: true)
        harness.limit = 2_100_000
        await leave(harness)
        XCTAssertEqual(harness.transfers.pages, ["book/p2.jpg", "book/p3.jpg", "book/p4.jpg"])
        try harness.transfers.end(0, status: 200, bytes: 50_000)
        XCTAssertNotNil(harness.offline.records["old"], "there still is room")
        try harness.transfers.end(1, status: 200, bytes: 60_000)
        // At once: the system may stop the app any moment.
        XCTAssertNil(harness.offline.records["old"])
        XCTAssertLessThan(harness.keeper.keptBytes, harness.limit)
        try harness.transfers.end(2, status: 200, bytes: 60_000)
        XCTAssertTrue(harness.isWhole("book"))

        // A launch for the transfers alone, where nobody is signed in yet.
        let gone = try await waiting(pages: 5, saved: 2)
        try gone.save("old", 1, of: 1, bytes: 2_000_000, automatic: true)
        gone.limit = 2_100_000
        await leave(gone)
        gone.offline.flushPendingWrites()
        let next = device([(path: "book", pages: 5)], like: gone, isOnScreen: false)
        next.limit = 2_100_000
        next.isReady = false
        next.showEverything()
        await settle()
        XCTAssertNotNil(next.offline.records["old"])
        for transfer in gone.transfers.all {
            try StubTransfers.end(transfer.note, status: 200, bytes: 60_000,
                                  for: next.transfers.receiver)
        }
        XCTAssertNil(next.offline.records["old"])
        XCTAssertTrue(next.isWhole("book"))
    }

    /// A volume that turns out not to fit goes, and what still arrives of it
    /// does not bring it back.
    func testAnArrivingVolumeThatDoesNotFitIsGivenUp() async throws {
        let harness = try await waiting(pages: 5, saved: 2)
        harness.limit = 2_000_000
        await leave(harness)
        XCTAssertEqual(harness.transfers.all.count, 3)
        try harness.transfers.end(0, status: 200, bytes: 2_500_000)
        XCTAssertNil(harness.offline.records["book"])
        try harness.transfers.end(1, status: 200, bytes: 10)
        XCTAssertNil(harness.offline.records["book"])
        XCTAssertEqual(harness.files("book"), [])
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

        let next = device(volumes, like: gone, isOnScreen: false)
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
        let next = device([(path: "book", pages: 5), (path: "mine", pages: 4)], like: gone,
                          isOnScreen: false)
        next.showEverything()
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

    /// The system can start the app for the transfers alone. It stops it
    /// again right after, so nothing begins before the app is on the screen.
    func testNothingBeginsBeforeTheAppIsOnTheScreen() async throws {
        let gone = try await leavingWhileDownloading(pages: 4, free: 10_000_000_000, wanted: true)
        let next = device([(path: "book", pages: 5), (path: "mine", pages: 4)], like: gone,
                          isOnScreen: false)
        var replies = 0
        next.courier.woken { replies += 1 }
        next.showEverything()
        await next.library.load()
        next.online.reportFail()
        let isOnline = await eventually { next.online.isOnline }
        XCTAssertTrue(isOnline)
        next.courier.resumeDownloads()
        await settle()
        XCTAssertEqual(next.keeper.targets, ["book"])
        XCTAssertEqual(next.hits(""), 0)
        XCTAssertTrue(next.offline.downloading.isEmpty)
        // What was handed over still arrives, and leaving is no news.
        next.courier.leave()
        await settle()
        XCTAssertEqual(next.transfers.all.count, 0)
        XCTAssertFalse(next.time.isRunning)
        try StubTransfers.end(gone.transfers.all[0].note, status: 200, for: next.transfers.receiver)
        XCTAssertEqual(next.offline.records["mine"]?.cachedCount, 3)
        next.transfers.receiver?.transfersDelivered()
        XCTAssertEqual(replies, 1)

        next.courier.comeForward()
        let isThere = await eventually { next.isWhole("mine") && next.isWhole("book") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(next.hits("mine"), 1)
        XCTAssertEqual(next.hits("book"), 3)
    }

    /// However the time ends that the app has left, the download is noted and
    /// its pages go to the system, or it goes on when the app is back.
    func testALineThatBreaksOnTheWayOutLosesNothing() async throws {
        let volumes = [(path: "mine", pages: 3)]
        let missing = ["mine/p1.jpg", "mine/p2.jpg"]
        for ending in ["nothing answers", "the page fails", "stopped in the app's own time"] {
            for isEnded in [false, true] {
                let what = "\(ending), \(isEnded ? "ended" : "stopped")"
                let harness = device(volumes)
                harness.showEverything()
                let out = AsyncGate(), renewal = AsyncGate()
                KeepingHarness.serve(volumes, status: { $0 == "mine/p1.jpg" ? 503 : 200 },
                                     hold: { if $0 == "mine/p1.jpg" { await out.wait() } })
                await harness.library.load()
                harness.offline.download(path: "mine", leaves: ["mine"])
                let isUnderway = await eventually { harness.hits("mine", "p1") == 1 }
                XCTAssertTrue(isUnderway, what)
                if ending == "nothing answers" { harness.refresh = { await renewal.wait() } }
                harness.courier.leave()
                XCTAssertEqual(noted(harness), ["mine"], "\(what): before anything can happen")
                switch ending {
                case "nothing answers":
                    harness.time.left = 4
                    await settle(0.05)
                    XCTAssertEqual(harness.transfers.all.count, 0, "\(what): it waits for the sign-in")
                    harness.time.left = 2
                    let isHandedOver = await eventually { harness.transfers.pages == missing }
                    XCTAssertTrue(isHandedOver, what)
                    await settle(0.05)
                    XCTAssertTrue(harness.time.isRunning, "\(what): the answer can still come")
                    harness.time.left = 1
                case "the page fails":
                    out.resume()
                default:
                    harness.isReady = false      // nothing more happens in this process
                    harness.time.left = 0
                }
                let isOver = await eventually { !harness.time.isRunning }
                XCTAssertTrue(isOver, what)
                XCTAssertEqual(harness.transfers.pages, harness.isReady ? missing : [], what)
                XCTAssertEqual(noted(harness), ["mine"], what)
                XCTAssertNil(harness.offline.toast, "\(what): it is not over")

                harness.offline.flushPendingWrites()
                let next = isEnded ? device(volumes, like: harness, isOnScreen: false) : harness
                KeepingHarness.serve(volumes)
                next.showEverything()
                next.isReady = true
                next.courier.comeForward()
                // Where the app was only stopped, its request ends now.
                if !isEnded { out.resume() }
                let isThere = await eventually {
                    next.isWhole("mine") && next.offline.downloading.isEmpty
                }
                XCTAssertTrue(isThere, what)
                XCTAssertEqual(next.offline.toast, "DL完了", what)
                XCTAssertEqual(noted(next), [], what)
                out.resume()
                renewal.resume()
            }
        }
    }

    /// The names of the pages may not have come yet.
    func testADownloadThatIsStillListedGoesOn() async throws {
        let volumes = [(path: "mine", pages: 2)]
        for isEnded in [false, true] {
            let harness = device(volumes)
            harness.showEverything()
            await harness.library.load()
            let listing = AsyncGate()
            KeepingHarness.serve(volumes, holdListing: { await listing.wait() })
            harness.offline.download(path: "mine", leaves: ["mine"])
            let isUnderway = await eventually { StubURLProtocol.hits(path: "api/v1/images") == 1 }
            XCTAssertTrue(isUnderway)
            harness.time.left = 4
            await leave(harness)
            XCTAssertEqual(harness.transfers.all.count, 0, "nobody knows the pages")
            XCTAssertEqual(noted(harness), ["mine"])

            let next = isEnded ? device(volumes, like: harness, isOnScreen: false) : harness
            KeepingHarness.serve(volumes)
            next.showEverything()
            next.courier.comeForward()
            let isThere = await eventually { next.isWhole("mine") }
            XCTAssertTrue(isThere, "ended: \(isEnded)")
            listing.resume()
        }
    }

    /// The list comes while the app still has time.
    func testADownloadListedOnTheWayOutIsHandedOver() async throws {
        let volumes = [(path: "mine", pages: 2)]
        let harness = device(volumes)
        harness.showEverything()
        await harness.library.load()
        let listing = AsyncGate(), out = AsyncGate()
        KeepingHarness.serve(volumes, hold: { _ in await out.wait() },
                             holdListing: { await listing.wait() })
        harness.offline.download(path: "mine", leaves: ["mine"])
        let isUnderway = await eventually { StubURLProtocol.hits(path: "api/v1/images") == 1 }
        XCTAssertTrue(isUnderway)
        harness.courier.leave()
        listing.resume()
        let isListed = await eventually { harness.hits("mine", "p0") == 1 }
        XCTAssertTrue(isListed)
        harness.time.left = 4
        let isOver = await eventually { !harness.time.isRunning }
        XCTAssertTrue(isOver)
        XCTAssertEqual(harness.transfers.pages, ["mine/p0.jpg", "mine/p1.jpg"])
        out.resume()
    }

    /// The server forgets the old sign-in when it is asked for a new one. So
    /// it is asked while an answer can be expected, and the app stays until
    /// it has it.
    func testTheAnswerToARenewalIsNotMissed() async throws {
        let harness = try await waiting(pages: 3)
        let answer = AsyncGate()
        harness.refresh = { await answer.wait() }
        harness.courier.leave()
        await settle(0.05)
        XCTAssertEqual(harness.renewals, 1, "at once, not when the time is up")
        XCTAssertEqual(harness.transfers.all.count, 0)
        harness.time.left = 2
        let isHandedOver = await eventually { harness.transfers.all.count == 3 }
        XCTAssertTrue(isHandedOver)
        await settle(0.05)
        XCTAssertTrue(harness.time.isRunning, "stopped now, nobody would be signed in")
        answer.resume()
        let isOver = await eventually { !harness.time.isRunning }
        XCTAssertTrue(isOver)
        XCTAssertEqual(harness.renewals, 1)

        // Too late to hear of it: the sign-in at hand has to do.
        for (left, renewals) in [(14.9, 0), (15, 1)] {
            let late = try await waiting(pages: 3)
            late.time.left = left
            await leave(late)
            XCTAssertEqual(late.renewals, renewals, "\(left) s left")
            XCTAssertEqual(late.transfers.all.count, 3, "\(left) s left")
        }
        // Nothing is to be handed over.
        let idle = device([(path: "book", pages: 3)])
        idle.showEverything()
        await idle.library.load()
        await leave(idle)
        XCTAssertEqual(idle.renewals, 0)
    }

    /// The system can stop the app once it has left, and wake it at any
    /// moment. It is quiet by then, and not before all is sent.
    func testTheAppIsQuietBeforeItIsStopped() async throws {
        let harness = try await waiting(pages: 3)
        harness.isSaving = true
        harness.courier.leave()
        let isHandedOver = await eventually { harness.transfers.all.count == 3 }
        XCTAssertTrue(isHandedOver)
        await settle(0.05)
        XCTAssertEqual(harness.shuts, [], "the page being read is not saved yet")
        harness.isSaving = false
        let isOver = await eventually { !harness.time.isRunning }
        XCTAssertTrue(isOver)
        XCTAssertEqual(harness.shuts, [true], "once, and while it had time")

        // There may never be an answer, nor the time that was promised.
        for ends in ["late", "runs out"] {
            let stuck = try await waiting(pages: 3)
            stuck.isSaving = true
            if ends == "late" { stuck.time.left = 14 }
            stuck.courier.leave()
            if ends == "late" {
                await settle(0.05)
            } else {
                stuck.time.runOut()
            }
            XCTAssertEqual(stuck.shuts.first, true, ends)
            XCTAssertFalse(stuck.time.isRunning, ends)
        }

        // Nor does it fetch on by itself when it is woken after that.
        let volumes = [(path: "mine", pages: 4)], first = AsyncGate()
        let cut = device(volumes)
        cut.showEverything()
        KeepingHarness.serve(volumes, hold: { _ in await first.wait() })
        cut.offline.download(path: "mine", leaves: ["mine"])
        let isUnderway = await eventually { cut.hits("mine") == 1 }
        XCTAssertTrue(isUnderway)
        cut.courier.leave()
        await settle(0.05)
        cut.time.runOut()
        first.resume()
        await settle()
        XCTAssertEqual(cut.hits("mine"), 1)

        // Back in time, it goes on.
        let back = try await waiting(pages: 3)
        back.isSaving = true
        back.courier.leave()
        await settle(0.05)
        back.courier.comeForward()
        back.isSaving = false
        await settle(0.05)
        XCTAssertEqual(back.shuts, [])
        back.time.runOut()
        XCTAssertEqual(back.shuts, [])
    }

    /// The system stops the app again as soon as it hears that the app is
    /// done with the transfers.
    func testTheSystemWaitsForTheAnswerToARenewal() async throws {
        for isAnswered in [true, false] {
            let harness = try await waiting(pages: 3)
            let answer = AsyncGate()
            harness.refresh = { await answer.wait() }
            harness.courier.leave()
            await settle(0.05)
            XCTAssertEqual(harness.renewals, 1)
            // Stopped before the answer, and woken.
            harness.time.left = 0.5
            let isOver = await eventually { !harness.time.isRunning }
            XCTAssertTrue(isOver)
            harness.time.left = 28
            var replies = 0
            harness.courier.woken { replies += 1 }
            harness.transfers.receiver?.transfersDelivered()
            await settle(0.05)
            XCTAssertEqual(replies, 0)
            if isAnswered { answer.resume() } else { harness.time.left = 0.5 }
            let isTold = await eventually { replies == 1 }
            XCTAssertTrue(isTold, "answered: \(isAnswered)")
            harness.transfers.receiver?.transfersDelivered()
            XCTAssertEqual(replies, 1)
            answer.resume()
        }
    }

    /// A page can wait for a new sign-in itself, and then it does not end
    /// when it is taken back. The others go all the same.
    func testARequestThatDoesNotEndKeepsNothingBack() async throws {
        let volumes = [(path: "mine", pages: 3), (path: "slow", pages: 2)]
        let harness = device(volumes)
        harness.showEverything()
        let answer = AsyncGate(), refusals = OSAllocatedUnfairLock(initialState: 0)
        harness.refresh = { await answer.wait() }
        KeepingHarness.serve(volumes, status: { page in
            guard page == "mine/p1.jpg" else { return 200 }
            return refusals.withLock { $0 += 1; return $0 } == 1 ? 401 : 200
        })
        await harness.library.load()
        harness.offline.download(path: "mine", leaves: ["mine"])
        let isWaiting = await eventually { harness.renewals == 1 }
        XCTAssertTrue(isWaiting)
        // Too late for a renewal of its own.
        harness.time.left = 4
        harness.courier.leave()
        await settle(0.05)
        XCTAssertEqual(harness.transfers.all.count, 0)
        harness.time.left = 2
        let isHandedOver = await eventually {
            harness.transfers.pages == ["mine/p1.jpg", "mine/p2.jpg"]
        }
        XCTAssertTrue(isHandedOver, "\(harness.transfers.pages)")
        await settle(0.05)
        XCTAssertTrue(harness.time.isRunning, "that answer must not be missed either")
        XCTAssertEqual(harness.renewals, 1)
        answer.resume()
        let isOver = await eventually { !harness.time.isRunning }
        XCTAssertTrue(isOver)
        await settle(0.05)
        XCTAssertEqual(harness.hits("mine"), 2, "the transfers have the rest")
        XCTAssertEqual(harness.offline.downloading.count, 1, "it waits, and has not failed")
        XCTAssertNil(harness.offline.toast)

        harness.courier.comeForward()
        let isThere = await eventually { harness.isWhole("mine") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(harness.offline.toast, "DL完了")
    }

    /// The line broke in the middle of a volume, before the app was ever
    /// left: the rest of that one is handed over, but none of one that had
    /// not been begun.
    func testAVolumeCutOffBeforeLeavingIsHandedOver() async throws {
        let volumes = [(path: "book", pages: 4), (path: "other", pages: 3)]
        for change in ["", "hidden", "deleted"] {
            let harness = device(volumes)
            let out = AsyncGate()
            KeepingHarness.serve(volumes, hold: { if $0 == "book/p2.jpg" { await out.wait() } })
            harness.read("book", of: 4, at: 2000)
            harness.read("other", of: 3, at: 1000)
            harness.showEverything()
            await harness.library.load()
            let isUnderway = await eventually { harness.hits("book", "p2") == 1 }
            XCTAssertTrue(isUnderway, change)
            XCTAssertEqual(harness.keeper.targets, ["book", "other"])

            KeepingHarness.serve(volumes, isReachable: false)
            // Something the user asked for has failed.
            _ = await harness.online.reportFail()?.value
            XCTAssertEqual(harness.online.state, .offline)
            if change == "hidden" {
                harness.visibility.testApply(owner: "o", revision: 2, roots: ["book"])
            } else if change == "deleted" {
                harness.offline.delete(path: "book", leaves: ["book"])
            }
            harness.time.left = 4
            await leave(harness)
            XCTAssertEqual(harness.transfers.pages,
                           change == "" ? ["book/p2.jpg", "book/p3.jpg"] : [], change)
            out.resume()
        }
    }

    /// Handed over before its first page was here, and called off again by a
    /// look out of reach: that volume was begun as well.
    func testAVolumeWithoutPagesIsHandedOverAgain() async throws {
        let harness = try await waiting(pages: 3)
        await leave(harness)
        let pages = harness.transfers.pages
        XCTAssertEqual(pages.count, 3)
        KeepingHarness.serve([(path: "book", pages: 3)], isReachable: false)
        _ = await harness.online.reportFail()?.value
        XCTAssertEqual(harness.online.state, .offline)
        harness.courier.comeForward()
        let isCalledOff = await eventually { harness.transfers.active.isEmpty }
        XCTAssertTrue(isCalledOff)
        await leave(harness)
        XCTAssertEqual(harness.transfers.active.map(\.page), pages)
        XCTAssertNil(harness.offline.records["book"])
    }

    /// A download that is taken up again fails because nobody answers, and
    /// the app has not heard of that yet: this is no refusal. Nor is it one
    /// when the sign-in has run out and nobody answers its renewal.
    func testABrokenLineIsNoRefusal() async throws {
        let volumes = [(path: "mine", pages: 2)]
        // nil: no answer at all.
        for status in [nil, 503, 401, 403, 404] {
            let what = status.map(String.init) ?? "no answer"
            let isRefusal = status == 403 || status == 404
            let gone = device(volumes)
            gone.showEverything()
            await gone.library.load()
            let listing = AsyncGate()
            KeepingHarness.serve(volumes, holdListing: { await listing.wait() })
            gone.offline.download(path: "mine", leaves: ["mine"])
            let isUnderway = await eventually { StubURLProtocol.hits(path: "api/v1/images") == 1 }
            XCTAssertTrue(isUnderway)
            gone.time.left = 4
            await leave(gone)

            let harness = device(volumes, like: gone, isOnScreen: false)
            let news = AsyncGate(), isFirst = OSAllocatedUnfairLock(initialState: true)
            harness.outageNews = news
            let answer = KeepingHarness.answers(volumes)
            let isFailing = { @Sendable (request: URLRequest) -> Bool in
                request.url!.path == "/api/v1/images" && isFirst.withLock { first in
                    defer { first = false }
                    return first
                }
            }
            if let status {
                StubURLProtocol.asyncHandler = { request in
                    isFailing(request) ? .init(status: status, body: Data()) : answer(request)
                }
            } else {
                KeepingHarness.serve(volumes)
                StubURLProtocol.isUnanswered = isFailing
            }
            harness.showEverything()
            harness.courier.comeForward()
            let isOver = await eventually { harness.offline.toast != nil }
            XCTAssertTrue(isOver, what)
            XCTAssertTrue(harness.online.isOnline, what)
            XCTAssertEqual(harness.offline.toast, isRefusal ? "DL失敗" : "DL完了", what)
            XCTAssertEqual(harness.isWhole("mine"), !isRefusal, what)
            XCTAssertEqual(noted(harness), [], what)
            StubURLProtocol.isUnanswered = nil
            news.resume()
            listing.resume()
        }
    }

    /// Each time the server is gone and found again is another chance for a
    /// download that is owed, however often that is.
    func testEveryOutageIsAnotherChance() async throws {
        let volumes = [(path: "mine", pages: 2)]
        let gone = device(volumes)
        gone.showEverything()
        await gone.library.load()
        let listing = AsyncGate()
        KeepingHarness.serve(volumes, holdListing: { await listing.wait() })
        gone.offline.download(path: "mine", leaves: ["mine"])
        let isUnderway = await eventually { StubURLProtocol.hits(path: "api/v1/images") == 1 }
        XCTAssertTrue(isUnderway)
        gone.time.left = 4
        await leave(gone)

        // It goes down with the first thing it is asked for.
        let harness = device(volumes, like: gone, isOnScreen: false)
        let isUp = OSAllocatedUnfairLock(initialState: true)
        let answer = KeepingHarness.answers(volumes)
        StubURLProtocol.asyncHandler = { request in
            let isDown = isUp.withLock { up in
                if request.url!.path == "/api/v1/images" { up = false }
                return !up
            }
            return isDown ? .init(status: 503, body: Data()) : answer(request)
        }
        harness.showEverything()
        harness.courier.comeForward()
        for outage in 1...5 {
            isUp.withLock { $0 = true }
            if outage > 1 { harness.online.retry() }
            let isGone = await eventually {
                StubURLProtocol.hits(path: "api/v1/images") == outage
                    && harness.online.state == .offline
            }
            XCTAssertTrue(isGone, "outage \(outage)")
            XCTAssertEqual(noted(harness), ["mine"], "outage \(outage)")
            XCTAssertNil(harness.offline.toast, "outage \(outage)")
        }
        KeepingHarness.serve(volumes)
        harness.online.retry()
        let isThere = await eventually { harness.isWhole("mine") }
        XCTAssertTrue(isThere)
        listing.resume()
    }

    /// So is each time the app comes back: what fails then is from the time
    /// before, although the download was taken up already the last time.
    func testEveryTimeAwayIsAnotherChance() async throws {
        let volumes = [(path: "mine", pages: 3)]
        let harness = device(volumes)
        harness.showEverything()
        // An error, but no sign that the server is out of reach.
        let answers = [AsyncGate(), AsyncGate()], asked = OSAllocatedUnfairLock(initialState: 0)
        let failed = OSAllocatedUnfairLock(initialState: 0)
        KeepingHarness.serve(volumes, status: { page in
            guard page == "mine/p1.jpg" else { return 200 }
            return failed.withLock { $0 += 1; return $0 } <= answers.count ? 500 : 200
        }, hold: { page in
            guard page == "mine/p1.jpg" else { return }
            let turn = asked.withLock { $0 += 1; return $0 }
            if turn <= answers.count { await answers[turn - 1].wait() }
        })
        await harness.library.load()
        harness.offline.download(path: "mine", leaves: ["mine"])
        for (i, answer) in answers.enumerated() {
            let isAsked = await eventually { harness.hits("mine", "p1") == i + 1 }
            XCTAssertTrue(isAsked, "\(i)")
            harness.courier.leave()
            if i == 0 {
                // It fails while the app is away, …
                answer.resume()
                let isOver = await eventually { !harness.time.isRunning }
                XCTAssertTrue(isOver)
                harness.courier.comeForward()
            } else {
                // … and right after it is back.
                harness.courier.comeForward()
                await settle(0.05)
                answer.resume()
            }
        }
        let isThere = await eventually { harness.isWhole("mine") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(harness.offline.toast, "DL完了")
        XCTAssertEqual(harness.hits("mine", "p1"), 3)
    }

    /// The app believes it is online when it comes back, and is not. What
    /// failed while it was away is taken up, fails again and is still owed.
    func testADownloadTakenUpOutOfReachIsStillOwed() async throws {
        let volumes = [(path: "mine", pages: 3)]
        let missing = ["mine/p1.jpg", "mine/p2.jpg"]
        let harness = device(volumes)
        harness.showEverything()
        let out = AsyncGate()
        KeepingHarness.serve(volumes, status: { $0 == "mine/p1.jpg" ? 503 : 200 },
                             hold: { if $0 == "mine/p1.jpg" { await out.wait() } })
        await harness.library.load()
        harness.offline.download(path: "mine", leaves: ["mine"])
        let isUnderway = await eventually { harness.hits("mine", "p1") == 1 }
        XCTAssertTrue(isUnderway)
        harness.courier.leave()
        out.resume()
        let isOver = await eventually { !harness.time.isRunning }
        XCTAssertTrue(isOver)
        XCTAssertEqual(harness.transfers.pages, missing)
        XCTAssertTrue(harness.offline.downloading.isEmpty, "it failed in the app")
        let isOnline = await eventually { harness.online.isOnline }
        XCTAssertTrue(isOnline)

        KeepingHarness.serve(volumes, isReachable: false)
        let lists = StubURLProtocol.hits(path: "api/v1/images")
        harness.courier.comeForward()
        let isOffline = await eventually { harness.online.state == .offline }
        XCTAssertTrue(isOffline)
        await settle()
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/images"), lists + 1)
        XCTAssertTrue(harness.offline.downloading.isEmpty)
        XCTAssertNil(harness.offline.toast, "it waits for the line")
        XCTAssertEqual(noted(harness), ["mine"])
        // Left again, the system waits for the line.
        await leave(harness)
        XCTAssertEqual(harness.transfers.active.map(\.page), missing)

        harness.courier.comeForward()
        KeepingHarness.serve(volumes)
        _ = await harness.online.retry().value
        let isThere = await eventually { harness.isWhole("mine") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(harness.offline.toast, "DL完了")
        XCTAssertEqual(noted(harness), [])
    }

    /// The app fetches nothing the transfers have: neither after it handed
    /// over, whatever changes, nor until they are called off.
    func testOnlyOneSideFetches() async throws {
        for isAsked in [false, true] {
            let harness = try await waiting(pages: 3)
            await leave(harness)
            XCTAssertEqual(harness.transfers.active.count, 3)
            harness.device.setExpensive(false)
            await settle(0.05)
            XCTAssertEqual(harness.hits("book"), 0, "they were handed over")

            let calledOff = AsyncGate()
            harness.transfers.calledOff = calledOff
            harness.courier.comeForward()
            if isAsked {
                harness.offline.download(path: "book", leaves: ["book"])
            } else {
                harness.keeper.replan(atOnce: true)
            }
            await settle(0.05)
            XCTAssertEqual(harness.transfers.active.count, 3)
            XCTAssertEqual(harness.hits("book"), 0, "they are not called off yet")
            calledOff.resume()
            let isThere = await eventually { harness.isWhole("book") }
            XCTAssertTrue(isThere, "asked for: \(isAsked)")
            XCTAssertEqual(harness.hits("book"), 3)
        }
    }

    /// The downloads the next launch would find.
    private func noted(_ harness: KeepingHarness) -> [String] {
        order(harness)?.downloads.map(\.path) ?? []
    }

    private func order(_ harness: KeepingHarness) -> Courier.Order? {
        (try? Data(contentsOf: harness.offline.directory.appendingPathComponent(Courier.orderFile)))
            .flatMap { try? JSONDecoder().decode(Courier.Order.self, from: $0) }
    }

    /// Looked at out of reach, the app calls the transfers off and cannot go
    /// on itself. So it hands over once more when it leaves.
    func testALookOutOfReachHandsOverAgain() async throws {
        let volumes = [(path: "book", pages: 5), (path: "mine", pages: 4)]
        let mine = ["mine/p2.jpg", "mine/p3.jpg"], book = (2...4).map { "book/p\($0).jpg" }
        for isEnded in [false, true] {
            for change in ["", "hidden", "deleted", "read to its end"] {
                let what = "\(isEnded ? "ended" : "stopped"), \(change)"
                let gone = try await leavingWhileDownloading(pages: 4, free: 10_000_000_000,
                                                             wanted: true)
                XCTAssertEqual(gone.transfers.pages, mine + book, what)
                gone.offline.flushPendingWrites()
                let harness = isEnded ? device(volumes, like: gone, isOnScreen: false) : gone
                let before = harness.transfers.all.count
                KeepingHarness.serve(volumes, isReachable: false)
                harness.showEverything()
                harness.time.left = 28
                _ = await harness.online.reportFail()?.value
                XCTAssertEqual(harness.online.state, .offline)
                harness.courier.comeForward()
                let isBack = await eventually {
                    harness.keeper.targets == ["book"] && harness.offline.downloading.isEmpty
                        && harness.transfers.active.isEmpty
                }
                XCTAssertTrue(isBack, what)
                XCTAssertNil(harness.offline.toast, "\(what): it waits for the line")

                switch change {
                case "hidden":
                    harness.visibility.testApply(owner: "o", revision: 9, roots: ["book", "mine"])
                case "deleted":
                    harness.offline.delete(path: "mine", leaves: ["mine"])
                    harness.offline.delete(path: "book", leaves: ["book"])
                case "read to its end":
                    harness.read("book", page: 4, of: 5, at: 2000)
                    harness.keeper.replan()
                default: break
                }
                await settle(0.05)
                await leave(harness)
                let again = Array(harness.transfers.pages.dropFirst(before))
                switch change {
                case "": XCTAssertEqual(again, mine + book, what)
                case "read to its end": XCTAssertEqual(again, mine, what)
                default: XCTAssertEqual(again, [], what)
                }
                if change == "" {
                    for (number, _) in harness.transfers.active {
                        try harness.transfers.end(number, status: 200)
                    }
                    XCTAssertTrue(harness.isWhole("mine"), what)
                    XCTAssertTrue(harness.isWhole("book"), what)
                } else if change == "hidden" {
                    XCTAssertEqual(noted(harness), ["mine"], what)
                }
            }
        }
    }

    /// Deleting a work also ends what was still to come of it, whether it
    /// was downloaded as a whole or by volumes.
    func testADeletedDownloadDoesNotGoOn() async throws {
        let volumes = [(path: "s/1", pages: 3), (path: "s/2", pages: 2), (path: "mine", pages: 2)]
        for (paths, held) in [(["s"], ["s/1/p1.jpg"]), (["s/1", "s/2"], ["s/1/p1.jpg", "s/2/p0.jpg"])] {
            for (path, left) in [("s", [String]()), ("s/1", ["s/2"])] {
                let what = "\(paths), \(path) deleted"
                let gone = device(volumes)
                gone.device.isExpensive = true
                let gates = Dictionary(uniqueKeysWithValues: held.map { ($0, AsyncGate()) })
                KeepingHarness.serve(volumes, hold: { await gates[$0]?.wait() })
                await gone.library.load()
                for path in paths {
                    gone.offline.download(path: path, leaves: path == "s" ? ["s/1", "s/2"] : [path])
                }
                let isUnderway = await eventually {
                    held.allSatisfy { gone.hits(String($0.dropLast(7)), String($0.suffix(6))) == 1 }
                }
                XCTAssertTrue(isUnderway, what)
                gone.time.left = 4
                await leave(gone)
                XCTAssertEqual(gone.transfers.pages, ["s/1/p1.jpg", "s/1/p2.jpg", "s/2/p0.jpg",
                                                      "s/2/p1.jpg"], what)
                gone.offline.flushPendingWrites()

                let next = device(volumes, like: gone, isOnScreen: false)
                next.device.isExpensive = true
                next.showEverything()
                await next.library.load()
                XCTAssertEqual(next.offline.records.keys.sorted(), ["s/1"], what)
                next.offline.delete(path: path, leaves: ["s/1"])
                if left.isEmpty {
                    try StubTransfers.end(gone.transfers.all[2].note, status: 200,
                                          for: next.transfers.receiver)
                    XCTAssertEqual(next.offline.records.count, 0, "\(what): a late page")
                }
                next.courier.comeForward()
                let isOver = await eventually {
                    left.allSatisfy(next.isWhole) && next.offline.downloading.isEmpty
                }
                XCTAssertTrue(isOver, what)
                await settle()
                XCTAssertEqual(next.offline.records.keys.sorted(), left, what)
                XCTAssertEqual(next.hits("s/1"), 0, what)
                XCTAssertEqual(next.hits("s/2"), left.isEmpty ? 0 : 2, what)
                for gate in gates.values { gate.resume() }
            }
        }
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

    /// The request that is out when the app leaves can fail before the app is
    /// back, or after; and so can the first one it sends then, whatever has
    /// arrived in between.
    func testAFailureOverTheGapDoesNotEndTheDownload() async throws {
        let volumes = [(path: "mine", pages: 5)]
        // "late": what was asked for before is answered once the app is back.
        let cases = [("p1", 28.0, "away", 0), ("p1", 28, "late", 0), ("p2", 28, "late", 0),
                     ("p2", 8, "back", 0), ("p4", 8, "back", 2)]
        for (page, left, failsWhen, arriving) in cases {
            for isForGood in [false, true] {
                let what = "\(page) \(failsWhen)\(isForGood ? " for good" : "")"
                let harness = device(volumes)
                harness.showEverything()
                let out = AsyncGate(), failures = OSAllocatedUnfairLock(initialState: 0)
                KeepingHarness.serve(volumes, status: { asked in
                    guard asked == "mine/\(page).jpg" else { return 200 }
                    return failures.withLock { $0 += 1; return $0 == 1 || isForGood ? 503 : 200 }
                }, hold: { if $0 == "mine/p1.jpg" { await out.wait() } })
                await harness.library.load()
                harness.offline.download(path: "mine", leaves: ["mine"])
                let isUnderway = await eventually { harness.hits("mine", "p1") == 1 }
                XCTAssertTrue(isUnderway, what)
                harness.time.left = left
                harness.courier.leave()
                if failsWhen != "late" {
                    out.resume()
                    let isAway = await eventually { !harness.time.isRunning }
                    XCTAssertTrue(isAway, what)
                    XCTAssertEqual(harness.transfers.all.count, page == "p1" ? 4 : 3, what)
                    for i in 0..<arriving { try harness.transfers.end(i, status: 200) }
                    let asked = harness.hits("mine")
                    await settle(0.05)
                    XCTAssertEqual(harness.offline.downloading.isEmpty, failsWhen == "away", what)
                    XCTAssertEqual(harness.hits("mine"), asked, "\(what): not while it is away")
                    XCTAssertNil(harness.offline.toast, what)
                }
                harness.courier.comeForward()
                await settle(0.05)
                out.resume()

                let isOver = await eventually {
                    harness.hits("mine", page) == 2 && harness.offline.downloading.isEmpty
                        && harness.isWhole("mine") != isForGood
                }
                XCTAssertTrue(isOver, what)
                await settle()
                // Tried again once, not over and over.
                XCTAssertEqual(harness.hits("mine", page), 2, what)
                XCTAssertEqual(harness.offline.toast, isForGood ? "DL失敗" : "DL完了", what)
            }
        }
    }

    /// The user's stop holds, also between coming back and the next page.
    func testAStoppedDownloadStaysStopped() async throws {
        let volumes = [(path: "mine", pages: 4)]
        let harness = device(volumes)
        harness.showEverything()
        let out = AsyncGate()
        KeepingHarness.serve(volumes, hold: { if $0 == "mine/p1.jpg" { await out.wait() } })
        await harness.library.load()
        harness.offline.download(path: "mine", leaves: ["mine"])
        let isUnderway = await eventually { harness.hits("mine", "p1") == 1 }
        XCTAssertTrue(isUnderway)
        harness.time.left = 4
        await leave(harness)
        harness.courier.comeForward()
        let isAskedAgain = await eventually { harness.hits("mine", "p1") == 2 }
        XCTAssertTrue(isAskedAgain)
        XCTAssertEqual(noted(harness), ["mine"])
        harness.offline.stop(path: "mine")
        XCTAssertEqual(noted(harness), [], "the app can be ended right after")
        out.resume()
        let isOver = await eventually { harness.offline.downloading.isEmpty }
        XCTAssertTrue(isOver)
        harness.courier.resumeDownloads()
        await settle()
        XCTAssertTrue(harness.offline.downloading.isEmpty)
        XCTAssertEqual(harness.hits("mine"), 3)
    }

    /// Once the sign-in is refused, no page more is handed over — until the
    /// app was back.
    func testUnauthorizedEndsTheHandover() async throws {
        let harness = try await waiting(pages: 6)
        let transfers = harness.transfers
        transfers.onStart = { count in
            if count == 2 { try? transfers.end(0, status: 401) }
        }
        await leave(harness)
        let isCalledOff = await eventually { transfers.cancelled == 1 }
        XCTAssertTrue(isCalledOff)
        await settle()
        XCTAssertEqual(transfers.all.count, 2)

        transfers.onStart = nil
        harness.courier.comeForward()
        await settle()
        await leave(harness)
        XCTAssertEqual(transfers.all.count, 2 + 6)
        XCTAssertEqual(transfers.cancelled, 1)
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
            let app = try await appWithTransfers()
            let model = app.model, transfers = app.transfers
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
            model.config.serverURLString = KeepingApp.server
            app.seedSignIn()
            model.didLogin()
            XCTAssertEqual(model.offline.scope, KeepingApp.scope)
            try arrive(1, "signed in again")
        }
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
    private func appWithTransfers() async throws -> KeepingApp {
        let app = try await KeepingApp([(path: "book", pages: 2)])
        addTeardownBlock { @MainActor in app.end() }
        let model = app.model, transfers = app.transfers
        app.device.isExpensive = true
        await model.library?.load()
        let isPlanned = await eventually { model.autoKeeper?.targets == ["book"] }
        XCTAssertTrue(isPlanned)
        XCTAssertEqual(model.phase, .ready)
        model.courier?.leave()
        let isSent = await eventually { transfers.all.count == 2 }
        XCTAssertTrue(isSent)
        return app
    }
}
