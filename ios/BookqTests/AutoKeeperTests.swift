import BookqCore
import os
import XCTest
@testable import Bookq

/// The volumes that are kept without being asked for, from the shelf to the
/// files.
@MainActor
final class AutoKeeperTests: XCTestCase {
    private var harnesses: [KeepingHarness] = []

    override func setUp() async throws { StubURLProtocol.reset() }

    override func tearDown() async throws {
        for harness in harnesses { harness.end() }
        harnesses = []
        StubURLProtocol.reset()
    }

    private func device(_ volumes: [(path: String, pages: Int)]) -> KeepingHarness {
        StubURLProtocol.requests = []
        let harness = KeepingHarness(volumes)
        harnesses.append(harness)
        return harness
    }

    /// Looks again at what to keep, twice, and gives it time to be wrong.
    private func replan(_ harness: KeepingHarness) async {
        for _ in 0..<2 {
            harness.keeper.replan()
            await settle()
        }
    }

    private func isIdle(_ harness: KeepingHarness, line: UInt = #line) async {
        let isIdle = await eventually { !harness.keeper.isFetching }
        XCTAssertTrue(isIdle, "it never stopped fetching", line: line)
    }

    // MARK: - What is fetched

    private static let fourWorks = ["a", "b", "c", "d"].flatMap { work in
        [(path: "\(work)/1", pages: 2), (path: "\(work)/2", pages: 2)]
    }

    /// The shelf shows a, b, c and d in this order.
    private func readFourWorks(_ harness: KeepingHarness) {
        for (i, work) in ["d", "c", "b", "a"].enumerated() {
            harness.read("\(work)/1", of: 2, at: 1000 + i)
        }
    }

    func testHiddenVolumesAreNeverFetched() async throws {
        for showAll in [false, true] {
            // The list is known before the library is.
            let known = device(Self.fourWorks)
            readFourWorks(known)
            known.visibility.testApply(owner: "o", revision: 1, roots: ["a"])
            known.visibility.showAll = showAll
            await known.library.load()
            var came = await eventually { ["b/1", "c/1", "d/1"].allSatisfy(known.isWhole) }
            XCTAssertTrue(came, "the three below the hidden one (全表示: \(showAll))")
            await isIdle(known)
            XCTAssertEqual(known.hits("a"), 0, "全表示: \(showAll)")
            XCTAssertNil(known.offline.records["a/1"])
            XCTAssertNil(known.offline.records["a/2"])

            // The library first.
            let unknown = device(Self.fourWorks)
            readFourWorks(unknown)
            unknown.visibility.showAll = showAll
            await unknown.library.load()
            await replan(unknown)
            XCTAssertFalse(unknown.library.tree.isEmpty)
            XCTAssertEqual(unknown.hits(""), 0, "nothing is known to be shown (全表示: \(showAll))")
            unknown.visibility.testApply(owner: "o", revision: 1, roots: ["a"])
            unknown.visibility.showAll = showAll
            came = await eventually { ["b/1", "c/1", "d/1"].allSatisfy(unknown.isWhole) }
            XCTAssertTrue(came, "the list came (全表示: \(showAll))")
            await isIdle(unknown)
            XCTAssertEqual(unknown.hits("a"), 0, "全表示: \(showAll)")
        }

        // Hidden while it is fetched.
        let harness = device(Self.fourWorks)
        let answer = AsyncGate()
        KeepingHarness.serve(Self.fourWorks, hold: { if $0 == "b/1/p0.jpg" { await answer.wait() } })
        readFourWorks(harness)
        harness.visibility.testApply(owner: "o", revision: 1, roots: ["a"])
        await harness.library.load()
        let isAsked = await eventually { harness.hits("b/1", "p0") == 1 }
        XCTAssertTrue(isAsked)
        harness.visibility.testApply(owner: "o", revision: 2, roots: ["a", "b"])
        answer.resume()
        let goesOn = await eventually { ["c/1", "d/1"].allSatisfy(harness.isWhole) }
        XCTAssertTrue(goesOn, "the others are still wanted")
        await isIdle(harness)
        XCTAssertEqual(harness.hits("b/1", "p1"), 0)
        XCTAssertEqual(harness.hits("b/2"), 0)
        XCTAssertEqual(harness.hits("a"), 0)
    }

    /// A busy device leaves low-priority work lying for minutes. Nothing that
    /// a page waits for may be of that kind.
    func testABusyDeviceDoesNotHoldItUp() async throws {
        let busy = (0..<2 * ProcessInfo.processInfo.activeProcessorCount).map { _ in
            Task.detached(priority: .utility) {
                while !Task.isCancelled { usleep(10_000) }
            }
        }
        defer { for one in busy { one.cancel() } }
        let harness = device([(path: "a/1", pages: 2)])
        harness.read("a/1", of: 2, at: 1000)
        harness.visibility.testApply(owner: "o", revision: 1, roots: [])
        await harness.library.load()
        let isWhole = await eventually { harness.isWhole("a/1") }
        XCTAssertTrue(isWhole)

        var free: Int64?
        let asking = Task { free = await SystemDevice().freeSpace() }
        let isTold = await eventually { free != nil }
        XCTAssertTrue(isTold, "how much space is left")
        for one in busy { one.cancel() }
        await asking.value
        XCTAssertGreaterThan(try XCTUnwrap(free), 0)
    }

    /// The reader goes on past what is hidden or has no pages.
    func testNextIsTheOneTheReaderGoesOnTo() async throws {
        let volumes = [(path: "a/1", pages: 2), (path: "a/2", pages: 0), (path: "a/3", pages: 2),
                       (path: "a/4", pages: 2), (path: "a/5", pages: 2)]
        for showAll in [false, true] {
            let harness = device(volumes)
            harness.read("a/1", of: 2, at: 1000)
            harness.visibility.testApply(owner: "o", revision: 1, roots: ["a/3"])
            harness.visibility.showAll = showAll
            await harness.library.load()
            let isKept = await eventually { ["a/1", "a/4"].allSatisfy(harness.isWhole) }
            XCTAssertTrue(isKept, "全表示: \(showAll)")
            await isIdle(harness)
            XCTAssertEqual(harness.keeper.targets, ["a/1", "a/4"], "全表示: \(showAll)")
            XCTAssertEqual(harness.hits("a/3"), 0, "it is hidden (全表示: \(showAll))")
            // 全表示モード has the reader go on into the hidden one; that one
            // is kept for nobody.
            XCTAssertEqual(harness.library.readingOrder(for: "a/1").chapters(after: "a/1").first?.fullPath,
                           showAll ? "a/3" : "a/4")
        }
    }

    /// A reader goes on into the next volumes, also one that came to the
    /// shelf meanwhile: what is kept goes with it before it is closed.
    func testReadingOnTakesTheTargetsAlong() async throws {
        let volumes = [(path: "a/1", pages: 3)] + (2...4).map { (path: "a/\($0)", pages: 2) }
        let harness = device(Array(volumes.prefix(2)))
        KeepingHarness.serve(Array(volumes.prefix(2)))
        harness.showEverything()
        await harness.library.load()
        let reader = await harness.open("a/1")
        reader.turn(.next)
        var isKept = await eventually { ["a/1", "a/2"].allSatisfy(harness.isWhole) }
        XCTAssertTrue(isKept)
        XCTAssertEqual(harness.keeper.targets, ["a/1", "a/2"])
        reader.turn(.next)
        let isFinished = await eventually { harness.keeper.targets == ["a/2"] }
        XCTAssertTrue(isFinished, "\(harness.keeper.targets)")

        reader.turn(.next)
        KeepingHarness.serve(volumes)
        await harness.library.load()
        isKept = await eventually { harness.isWhole("a/3") }
        XCTAssertTrue(isKept, "it has come after the volume being read")
        XCTAssertEqual(harness.hits("a/4"), 0)
        reader.turn(.next)
        reader.turn(.next)
        let isFront = await eventually { harness.keeper.targets == ["a/3", "a/4"] }
        XCTAssertTrue(isFront, "\(harness.keeper.targets)")
        isKept = await eventually { harness.isWhole("a/4") }
        XCTAssertTrue(isKept, "the reader is in the volume before")
        reader.close()
    }

    /// Of the volumes the reader has joined, only those that were on screen
    /// have been read. The others go as if it had never been opened.
    func testOnlyVolumesOnScreenHaveBeenRead() async throws {
        let volumes = (1...4).map { (path: "a/\($0)", pages: 2) } + [(path: "b/1", pages: 2)]
        let harness = device(volumes)
        for volume in volumes {
            try harness.save(volume.path, 2, of: 2, automatic: true,
                             readAt: volume.path == "b/1" ? 5 : 1)
        }
        harness.showEverything()
        await harness.library.load()
        func readSince() -> [String] {
            harness.offline.records.filter { $0.value.lastReadAt > 5 }.map(\.key).sorted()
        }
        let reader = await harness.open("a/2")
        XCTAssertEqual(readSince(), ["a/2"])
        reader.turn(.next)
        reader.turn(.next)
        XCTAssertEqual(readSince(), ["a/2", "a/3"])
        reader.close()
        let isTarget = await eventually { harness.keeper.targets == ["a/3", "a/4"] }
        XCTAssertTrue(isTarget, "\(harness.keeper.targets)")

        harness.limit = 100
        let isGone = await eventually { harness.offline.records["a/1"] == nil }
        XCTAssertTrue(isGone, "nobody has read it for longer than the other work")
        await isIdle(harness)
        XCTAssertTrue(["a/2", "a/3", "a/4", "b/1"].allSatisfy(harness.isWhole))
    }

    /// A reader goes through a work without closing. What it has left behind
    /// gives way to what comes next, but not what can be turned back to.
    func testVolumesLeftBehindMakeRoom() async throws {
        let harness = device((1...6).map { (path: "a/\($0)", pages: 8) })
        harness.limit = 200
        harness.showEverything()
        await harness.library.load()
        let reader = await harness.open("a/1")
        func turn(_ pages: Int) { for _ in 0..<pages { reader.turn(.next) } }
        turn(1)
        let isBegun = await eventually { harness.isWhole("a/1") }
        XCTAssertTrue(isBegun)
        turn(6)
        for n in 1...5 {
            let isKept = await eventually { harness.isWhole("a/\(n + 1)") }
            XCTAssertTrue(isKept, "there was no room for a/\(n + 1)")
            // The third page: the way back is still prefetched.
            turn(3)
            await replan(harness)
            await isIdle(harness)
            XCTAssertTrue(harness.isWhole("a/\(n)"), "a/\(n) can be turned back to")
            turn(5)
        }
        XCTAssertEqual(harness.progress.recentEntries.first?.path, "a/6")
        reader.close()
    }

    /// Offline nothing could come in their place, and turned back to they
    /// could not be read.
    func testVolumesLeftBehindStayWhileOffline() async throws {
        let volumes = (1...3).map { (path: "a/\($0)", pages: 8) }
        let harness = device(volumes)
        for volume in volumes { try harness.save(volume.path, 8, of: 8, automatic: true) }
        harness.showEverything()
        await harness.library.load()
        let reader = await harness.open("a/1")
        KeepingHarness.serve(volumes, isReachable: false)
        _ = await harness.online.reportFail()?.value
        XCTAssertEqual(harness.online.state, .offline)
        for _ in 0..<14 { reader.turn(.next) }
        let isSaved = await eventually {
            harness.progress.recentEntries.first?.path == "a/2"
        }
        XCTAssertTrue(isSaved)
        // No room is left.
        harness.limit = 240
        await replan(harness)
        XCTAssertEqual(volumes.map(\.path).filter(harness.isWhole), ["a/1", "a/2", "a/3"],
                       "\(harness.keeper.targets) of \(harness.keeper.keptBytes)")

        // The next turn with a server lets it go.
        KeepingHarness.serve(volumes)
        harness.online.reportSuccess()
        reader.turn(.next)
        let isGone = await eventually { harness.offline.records["a/1"] == nil }
        XCTAssertTrue(isGone)
        XCTAssertTrue(["a/2", "a/3"].allSatisfy(harness.isWhole))
        reader.close()
    }

    /// Two windows show the volume. It is read for as long as one does.
    func testAVolumeAnotherReaderIsInStays() async throws {
        let harness = device((1...3).map { (path: "a/\($0)", pages: 8) })
        for n in 1...3 { try harness.save("a/\(n)", 8, of: 8, automatic: true) }
        harness.showEverything()
        await harness.library.load()
        let one = await harness.open("a/1"), other = await harness.open("a/1")
        for _ in 0..<14 { one.turn(.next) }
        harness.limit = 200
        await replan(harness)
        await isIdle(harness)
        XCTAssertTrue(["a/1", "a/2"].allSatisfy(harness.isWhole))
        XCTAssertFalse(harness.isWhole("a/3"), "there is no room for three")
        other.close()
        let isKept = await eventually { harness.isWhole("a/3") }
        XCTAssertTrue(isKept)
        XCTAssertNil(harness.offline.records["a/1"])
        one.close()
    }

    func testACostlyLineStopsAutomaticPagesOnly() async throws {
        let volumes = [(path: "book", pages: 3), (path: "mine", pages: 3)]
        let harness = device(volumes)
        let first = AsyncGate(), manual = AsyncGate()
        KeepingHarness.serve(volumes, hold: {
            if $0 == "book/p0.jpg" { await first.wait() }
            if $0 == "mine/p1.jpg" { await manual.wait() }
        })
        harness.read("book", of: 3, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let isAsked = await eventually { harness.hits("book") == 1 }
        XCTAssertTrue(isAsked)
        harness.device.setExpensive(true)
        first.resume()
        await isIdle(harness)
        await replan(harness)
        XCTAssertEqual(harness.hits("book"), 1)
        XCTAssertEqual(harness.offline.records["book"]?.cachedCount, 1, "the page it had is kept")

        harness.offline.download(path: "mine", leaves: ["mine"])
        let isUnderway = await eventually { harness.hits("mine", "p1") == 1 }
        XCTAssertTrue(isUnderway, "the user's download does not care about the line")
        harness.device.setExpensive(false)
        await replan(harness)
        XCTAssertEqual(harness.hits("book"), 1, "it waits for the user's download")
        manual.resume()
        let isThere = await eventually { harness.isWhole("mine") && harness.isWhole("book") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(harness.hits("mine"), 3)
        XCTAssertEqual(harness.hits("book"), 3)
    }

    // MARK: - Room

    func testAVolumeLargerThanTheRoomIsGivenUp() async throws {
        let harness = device([(path: "book", pages: 5)])
        harness.limit = 25
        harness.read("book", of: 5, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let isTried = await eventually { harness.hits("book") == 3 }
        XCTAssertTrue(isTried)
        await isIdle(harness)
        XCTAssertNil(harness.offline.records["book"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.offline.dirURL(for: "book").path))
        await replan(harness)
        XCTAssertEqual(harness.hits("book"), 3)

        // Nor does another process try it again.
        let next = KeepingHarness([(path: "book", pages: 5)], like: harness)
        harnesses.append(next)
        next.limit = 25
        next.showEverything()
        await next.library.load()
        await replan(next)
        XCTAssertEqual(next.keeper.targets, ["book"])
        XCTAssertEqual(next.hits("book"), 3)

        next.limit = 100
        let isThere = await eventually { next.isWhole("book") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(next.offline.records["book"]?.cachedCount, 5)
    }

    func testLessRoomRemovesAtOnce() async throws {
        let volumes = ["x", "y", "z", "mine"].map { (path: $0, pages: 3) }
        let harness = device(volumes)
        harness.limit = 100
        try harness.save("x", 3, of: 3, automatic: true, readAt: 300)
        try harness.save("y", 3, of: 3, automatic: true, readAt: 100)
        try harness.save("z", 3, of: 3, automatic: true, readAt: 200)
        try harness.save("mine", 3, of: 3, automatic: false, readAt: 1)
        harness.showEverything()
        await harness.library.load()
        await replan(harness)
        XCTAssertEqual(harness.offline.records.count, 4, "there is room for all")

        harness.limit = 50
        let isGone = await eventually { harness.offline.records.count == 2 }
        XCTAssertTrue(isGone)
        XCTAssertEqual(harness.offline.records.keys.sorted(), ["mine", "x"])
        for leaf in ["y", "z"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: harness.offline.dirURL(for: leaf).path), leaf)
        }
        XCTAssertEqual(harness.files("x").count, 3)
        XCTAssertEqual(harness.files("mine").count, 3)
        XCTAssertNil(harness.offline.toast, "nobody asked for it, so nothing is said")
        XCTAssertEqual(harness.hits(""), 0)
    }

    /// What the server cannot give is not asked for again and again, and
    /// does not keep the rest from coming.
    func testAPageThatCannotBeReadIsNotAskedForAgain() async throws {
        let volumes = [(path: "book", pages: 3), (path: "other", pages: 2)]
        let harness = device(volumes)
        KeepingHarness.serve(volumes, status: { $0 == "book/p1.jpg" ? 404 : 200 })
        harness.read("other", of: 2, at: 1000)
        harness.read("book", of: 3, at: 2000)
        harness.showEverything()
        await harness.library.load()
        let came = await eventually { harness.isWhole("other") }
        XCTAssertTrue(came)
        await replan(harness)
        XCTAssertEqual(harness.offline.records["book"]?.cachedCount, 2)
        XCTAssertEqual(harness.hits("book"), 3)
        for _ in 0..<3 {
            harness.keeper.treeChanged()
            await settle()
        }
        XCTAssertEqual(harness.hits("book", "p1"), 2)
        XCTAssertEqual(harness.hits("book"), 4)
    }

    /// `book` is wanted, but the server fails with every page of it.
    private func failing() async throws -> KeepingHarness {
        let volumes = [(path: "book", pages: 2)]
        let harness = device(volumes)
        KeepingHarness.serve(volumes, status: { _ in 503 })
        harness.read("book", of: 2, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let isAsleep = await eventually { harness.clock.sleeping == 1 && !harness.keeper.isFetching }
        XCTAssertTrue(isAsleep)
        XCTAssertEqual(harness.hits("book"), 2)
        return harness
    }

    /// A server that does not answer is asked again later, by itself, and
    /// not before.
    func testAFailureIsTriedAgainLater() async throws {
        let harness = try await failing()
        var states: [OnlineStatusStore.State] = []
        let watch = harness.online.$state.removeDuplicates().sink { states.append($0) }
        defer { watch.cancel() }
        await settle()
        XCTAssertEqual(states, [.online], "nobody asked for these pages")

        // Something the user does fails too, and the probe finds the server.
        let cycle = harness.online.reportFail()
        let isBack = await cycle?.value
        XCTAssertEqual(isBack, true)
        XCTAssertEqual(states, [.online, .connecting, .online])
        await replan(harness)
        XCTAssertEqual(harness.hits("book"), 2, "it still waits")
        XCTAssertEqual(harness.clock.asked, [AutoKeeper.firstPause])

        KeepingHarness.serve([(path: "book", pages: 2)])
        harness.clock.advance(by: AutoKeeper.firstPause)
        let came = await eventually { harness.isWhole("book") }
        XCTAssertTrue(came)
    }

    /// What gives reason to try again does so at once, however long the
    /// pause. (`KeepingAppTests` has those that `AppModel` tells of.)
    func testNewsEndsThePause() async throws {
        let news: [(String, (KeepingHarness) async -> Void)] = [
            ("another line", { $0.device.setExpensive(false) }),
            ("the battery", { $0.device.setLowPower(false) }),
            ("a reader closed", { await $0.openAndClose("book") }),
            ("another volume is read", { $0.read("other", of: 2, at: 1_000_000) }),
            ("the app is looked at", { $0.courier.comeForward() }),
            ("the app is back", {
                $0.courier.leave()
                await settle(0.05)
                $0.courier.comeForward()
            }),
        ]
        for (what, happen) in news {
            let harness = try await failing()
            KeepingHarness.serve([(path: "book", pages: 2)])
            harness.keeper.replan()
            await settle()
            XCTAssertEqual(harness.hits("book"), 2, "\(what): it did not wait")
            await happen(harness)
            let came = await eventually { harness.isWhole("book") }
            XCTAssertTrue(came, what)
            XCTAssertEqual(harness.clock.now, 0, what)
        }
    }

    /// The news can come before the request of the time before has failed.
    func testNewsDuringARequestIsNotForgotten() async throws {
        let volumes = [(path: "book", pages: 3)]
        for (failing, isTriedAtOnce) in [("p0", true), ("p1", false)] {
            let harness = device(volumes)
            let answer = AsyncGate(), asked = OSAllocatedUnfairLock(initialState: 0)
            KeepingHarness.serve(volumes, status: { page in
                guard page == "book/\(failing).jpg" else { return 200 }
                return asked.withLock { $0 += 1; return $0 } == 1 ? 503 : 200
            }, hold: { if $0 == "book/p0.jpg" { await answer.wait() } })
            harness.read("book", of: 3, at: 1000)
            harness.showEverything()
            await harness.library.load()
            let isAsked = await eventually { harness.hits("book", "p0") == 1 }
            XCTAssertTrue(isAsked)
            harness.device.setExpensive(false)
            await settle(0.05)
            answer.resume()
            if isTriedAtOnce {
                let came = await eventually { harness.isWhole("book") }
                XCTAssertTrue(came, "the failure is from before the news")
                XCTAssertEqual(harness.clock.asked, [])
            } else {
                let isAsleep = await eventually { harness.clock.sleeping == 1 }
                XCTAssertTrue(isAsleep, "this one was asked for since")
                await isIdle(harness)
                await settle()
                XCTAssertEqual(harness.hits("book", "p1"), 1)
            }
        }
    }

    /// A page the keeper asks for must not take the shelf offline.
    func testAnUnaskedFailureLeavesTheAppOnline() async throws {
        let volumes = [(path: "book", pages: 2), (path: "mine", pages: 1)]
        let harness = device(volumes)
        var states: [OnlineStatusStore.State] = []
        let watch = harness.online.$state.removeDuplicates().sink { states.append($0) }
        defer { watch.cancel() }
        KeepingHarness.serve(volumes, status: { _ in 502 })
        harness.read("book", of: 2, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let hasFailed = await eventually { harness.clock.sleeping == 1 }
        XCTAssertTrue(hasFailed)
        await settle()
        XCTAssertEqual(states, [.online])
        // What the user asks for says so.
        harness.offline.download(path: "mine", leaves: ["mine"])
        let isTold = await eventually { states.contains(.connecting) }
        XCTAssertTrue(isTold)
    }

    /// Once the server was given up, its return is a reason to try again.
    func testAServerFoundAgainEndsThePause() async throws {
        let harness = try await failing()
        let volumes = [(path: "book", pages: 2)]
        KeepingHarness.serve(volumes, isHealthy: false)
        let cycle = harness.online.reportFail()
        let isBack = await cycle?.value
        XCTAssertEqual(isBack, false)
        KeepingHarness.serve(volumes)
        XCTAssertEqual(harness.hits("book"), 2)
        harness.online.retry()
        let came = await eventually { harness.isWhole("book") }
        XCTAssertTrue(came)
    }

    // MARK: - What the user does

    func testADeletedVolumeWaitsUntilItIsOpened() async throws {
        let harness = device([(path: "a/1", pages: 2)])
        harness.read("a/1", of: 2, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let isThere = await eventually { harness.isWhole("a/1") }
        XCTAssertTrue(isThere)
        await isIdle(harness)

        harness.offline.delete(path: "a", leaves: ["a/1"])
        StubURLProtocol.requests = []
        await replan(harness)
        XCTAssertEqual(harness.keeper.targets, ["a/1"])
        XCTAssertEqual(harness.hits("a/1"), 0)
        XCTAssertNil(harness.offline.records["a/1"])

        await harness.openAndClose("a/1")
        let isBack = await eventually { harness.isWhole("a/1") }
        XCTAssertTrue(isBack)
        XCTAssertEqual(harness.hits("a/1"), 2)
    }

    func testDeletingStopsTheAutomaticFetch() async throws {
        // Deleted by its own row, and by its work before the list knew it.
        for (held, leaves) in [("p1.jpg", ["a/1"]), ("p0.jpg", [])] {
            let volumes = [(path: "a/1", pages: 3)]
            let harness = device(volumes)
            let answer = AsyncGate()
            KeepingHarness.serve(volumes, hold: { if $0 == "a/1/\(held)" { await answer.wait() } })
            harness.read("a/1", of: 3, at: 1000)
            harness.showEverything()
            await harness.library.load()
            let isAsked = await eventually { harness.hits("a/1", held) == 1 }
            XCTAssertTrue(isAsked)
            XCTAssertEqual(harness.offline.records["a/1"]?.cachedCount, leaves.isEmpty ? nil : 1)
            let before = harness.hits("a/1")

            harness.offline.delete(path: "a", leaves: leaves)
            func isGone(_ when: String) {
                XCTAssertNil(harness.offline.records["a/1"], "\(held) \(when)")
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: harness.offline.dirURL(for: "a/1").path), "\(held) \(when)")
            }
            isGone("at once")
            XCTAssertFalse(harness.keeper.isFetching)
            answer.resume()
            await replan(harness)
            isGone("after the answer")
            XCTAssertEqual(harness.hits("a/1"), before)
            XCTAssertNotEqual(harness.offline.toast, "ダウンロード中のため削除できません")
        }
    }

    /// The button counts only what the user downloaded, so it deletes no more.
    func testTheButtonDeletesOnlyWhatItCounts() async throws {
        let harness = device([(path: "s/1", pages: 3), (path: "s/2", pages: 2)])
        harness.device.isExpensive = true
        harness.showEverything()
        await harness.library.load()
        try harness.save("s/1", 1, of: 3, automatic: false)
        try harness.save("s/2", 2, of: 2, automatic: true)
        let work = ["s/1", "s/2"]
        XCTAssertEqual(harness.offline.buttonState("s", leaves: work), .partial)
        XCTAssertEqual(harness.offline.partialProgress(leaves: work).cached, 1)
        harness.offline.delete(path: "s", leaves: work, onlyDownloads: true)
        await harness.offline.lastDelete?.value
        XCTAssertNil(harness.offline.records["s/1"])
        XCTAssertEqual(harness.files("s/1"), [])
        XCTAssertTrue(harness.isWhole("s/2"))
        XCTAssertTrue(harness.keeper.isDeleted("s/1"))
        XCTAssertFalse(harness.keeper.isDeleted("s/2"), "it may come back by itself")
        XCTAssertEqual(harness.offline.buttonState("s", leaves: work), .idle)

        // The list shows both kinds and deletes both.
        try harness.save("s/1", 1, of: 3, automatic: false)
        harness.offline.delete(path: "s", leaves: work)
        XCTAssertEqual(harness.offline.records.count, 0)
        XCTAssertTrue(harness.keeper.isDeleted("s/2"))
    }

    /// Nor does it take away the volume that is just coming.
    func testTheButtonLeavesTheVolumeBeingFetched() async throws {
        let volumes = [(path: "s/1", pages: 2), (path: "s/2", pages: 2)]
        let harness = device(volumes)
        let answer = AsyncGate()
        KeepingHarness.serve(volumes, hold: { if $0 == "s/2/p0.jpg" { await answer.wait() } })
        try harness.save("s/1", 1, of: 2, automatic: false)
        harness.read("s/1", of: 2, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let isAsked = await eventually { harness.hits("s/2", "p0") == 1 }
        XCTAssertTrue(isAsked)
        XCTAssertNil(harness.offline.records["s/2"])
        harness.offline.delete(path: "s", leaves: ["s/1", "s/2"], onlyDownloads: true)
        answer.resume()
        let came = await eventually { harness.isWhole("s/2") }
        XCTAssertTrue(came)
        XCTAssertEqual(harness.hits("s/2", "p0"), 1)
        XCTAssertNil(harness.offline.records["s/1"])
    }

    func testAnAutomaticVolumeOpensOffline() async throws {
        let harness = device([(path: "a/1", pages: 2), (path: "b/1", pages: 2)])
        harness.read("a/1", of: 2, at: 1000)
        harness.showEverything()
        await harness.library.load()
        let isThere = await eventually { harness.isWhole("a/1") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(harness.offline.records["a/1"]?.isAutomatic, true)

        harness.online.reportFail()
        XCTAssertFalse(harness.online.isOnline)
        XCTAssertEqual(harness.library.levelFolders(path: "").map(\.path), ["a"])
        XCTAssertEqual(harness.library.levelFolders(path: "a").map(\.path), ["a/1"])
        XCTAssertTrue(harness.library.readable("a/1"))
        XCTAssertTrue(harness.library.workReadable("a/1"))
        for name in KeepingHarness.names(2) {
            let url = harness.api.pageURL(folder: "a/1", name: name, original: false)
            let file = try XCTUnwrap(harness.offline.fileIndex.candidateFile(for: url))
            XCTAssertEqual(try Data(contentsOf: file).count, 10)
        }
        XCTAssertEqual(harness.offline.downloadedNames(leaf: "a/1"), KeepingHarness.names(2))
    }

    /// Out of the server's reach a few pages can be read, but the rest of a
    /// damaged file is not there to be fetched later.
    func testADamagedVolumeIsNotToBeFinished() async throws {
        let harness = KeepingHarness([], isServed: false)
        harnesses.append(harness)
        harness.device.isExpensive = true
        StubLibrary.shelf(["S/1.zip", "T/1.zip"], broken: ["S/1.zip"]).serve()
        harness.showEverything()
        for leaf in ["S/1.zip", "T/1.zip"] {
            harness.read(leaf, of: 2, at: 1000)
            try harness.save(leaf, 1, of: 2, automatic: true)
        }
        await harness.library.loadAndCheck()
        XCTAssertTrue(harness.library.isBroken("S/1.zip"))
        StubURLProtocol.failWith = .notConnectedToInternet
        harness.online.reportFail()
        harness.keeper.replan()
        XCTAssertFalse(harness.library.isBroken("S/1.zip"))
        XCTAssertEqual(harness.keeper.unfinished().volumes.map(\.leaf), ["T/1.zip"])
    }

    func testDownloadingAnAutomaticVolumeOnlyMarksIt() async throws {
        let harness = device([(path: "book", pages: 3), (path: "s/1", pages: 3), (path: "s/2", pages: 3)])
        await harness.library.load()
        try harness.save("book", 3, of: 3, automatic: true)
        XCTAssertEqual(harness.offline.buttonState("book", leaves: ["book"]), .idle)
        harness.offline.download(path: "book", leaves: ["book"])
        XCTAssertEqual(harness.offline.records["book"]?.isAutomatic, false, "from the tap on")
        let isOver = await eventually { harness.offline.downloading.isEmpty }
        XCTAssertTrue(isOver)
        XCTAssertEqual(harness.offline.buttonState("book", leaves: ["book"]), .complete)
        XCTAssertEqual(harness.hits("book"), 0)
        harness.showEverything()
        harness.limit = 0
        await replan(harness)
        XCTAssertTrue(harness.isWhole("book"))

        // One volume of a work by hand, the other by itself.
        let work = ["s/1", "s/2"]
        try harness.save("s/1", 3, of: 3, automatic: false)
        let without = harness.offline.buttonState("s", leaves: work)
        harness.limit = KeepingHarness.limit
        try harness.save("s/2", 2, of: 3, automatic: true)
        XCTAssertEqual(without, .idle)
        XCTAssertEqual(harness.offline.buttonState("s", leaves: work), without)
        harness.offline.download(path: "s", leaves: work)
        let isComplete = await eventually { harness.offline.buttonState("s", leaves: work) == .complete }
        XCTAssertTrue(isComplete)
        XCTAssertEqual(harness.hits("s/1"), 0)
        XCTAssertEqual(harness.hits("s/2"), 1)
        XCTAssertEqual(harness.hits("s/2", "p2"), 1)
        XCTAssertEqual(harness.offline.records["s/2"]?.isAutomatic, false)
    }

    // MARK: - What is shown

    func testTheListTellsTheTwoKindsApart() async throws {
        let harness = device(["mine", "kept", "both"].flatMap {
            [(path: "\($0)/1", pages: 1), (path: "\($0)/2", pages: 1)]
        })
        harness.showEverything()
        await harness.library.load()
        try harness.save("mine/1", 1, of: 1, automatic: false)
        try harness.save("mine/2", 1, of: 1, automatic: false)
        try harness.save("kept/1", 1, of: 1, automatic: true)
        try harness.save("both/1", 1, of: 1, automatic: true)
        try harness.save("both/2", 1, of: 1, automatic: false)
        func row(_ key: String) -> DownloadGroup? {
            harness.library.downloadGroups().first { $0.key == key }
        }
        XCTAssertEqual(row("mine")?.originText, "ダウンロード済み")
        XCTAssertEqual(row("mine")?.stateText, "完了")
        XCTAssertEqual(row("kept")?.originText, "自動保存")
        XCTAssertEqual(row("kept")?.stateText, "1/2 冊")
        XCTAssertEqual(row("both")?.originText, "ダウンロード済み・自動保存")
        XCTAssertEqual(row("both")?.stateText, "完了")
        // The question before a delete counts both kinds.
        let question = OfflineDeleteRequest.make(path: "both", leaves: ["both/1", "both/2"],
                                                 offline: harness.offline, library: harness.library)
        XCTAssertEqual(question.bytes, 20)
        // A row for a download without a page yet says nothing.
        harness.offline.download(path: "kept/2", leaves: ["kept/2"])
        harness.offline.removeAutomatic(["kept/1"])
        XCTAssertNotNil(row("kept"))
        XCTAssertNil(row("kept")?.originText)
    }

    func testTheTwoSharesAddUpToTheTotal() async throws {
        let harness = device([(path: "mine", pages: 7), (path: "kept", pages: 2)])
        harness.showEverything()
        await harness.library.load()
        try harness.save("mine", 7, of: 7, automatic: false)
        try harness.save("kept", 2, of: 2, automatic: true)
        try harness.keepPreviews(5, of: "mine", leaves: ["mine"])
        try harness.keepPreviews(10, of: "kept", leaves: ["kept"])
        var summary = harness.library.downloadSummary()
        XCTAssertEqual(summary.downloadedBytes, 70)
        XCTAssertEqual(summary.automaticBytes, 20)
        XCTAssertEqual(summary.bytes, 90)
        XCTAssertEqual(summary.works, 2)
        XCTAssertEqual(harness.keeper.keptBytes, 30)
        // A hidden work takes room, but nothing on the screen tells of it.
        harness.visibility.testApply(owner: "o", revision: 2, roots: ["kept"])
        summary = harness.library.downloadSummary()
        XCTAssertEqual(summary, .init(works: 1, bytes: 70))
        XCTAssertEqual(harness.keeper.keptBytes, 30)

        let chapters = device([(path: "book/1", pages: 2), (path: "book/2", pages: 2)])
        for leaf in ["book/1", "book/2"] { try chapters.save(leaf, 2, of: 2, automatic: true) }
        try chapters.keepPreviews(10, of: "book", leaves: ["book/1", "book/2"])
        XCTAssertEqual(chapters.keeper.keptBytes, 50)
    }
}
