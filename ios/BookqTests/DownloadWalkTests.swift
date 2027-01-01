import BookqCore
import os
import XCTest
@testable import Bookq

/// Everything that can happen to a volume on its way to the device, in every
/// order up to a length: what must hold however it goes.
@MainActor
final class DownloadWalkTests: XCTestCase {
    override func setUp() async throws { StubURLProtocol.reset() }
    override func tearDown() async throws { StubURLProtocol.reset() }

    /// A download the user started is never lost, but for a failure on the
    /// screen after the server has answered there; it never begins by itself
    /// once it was stopped or deleted, and no page is fetched twice at once.
    func testTheUsersDownloadInEveryOrder() async throws {
        // Six reach: leave, time is up, two pages arrive, back, the first
        // request fails.
        try await walk(.asked, upTo: 6)
    }

    /// The same for a volume nobody asked for, which nobody stops either.
    func testAnAutomaticVolumeInEveryOrder() async throws {
        try await walk(.unasked, upTo: 5)
    }

    /// The orders of the length that is walked now, and those that go on.
    private var open: [[Walk.Move]] = []
    private var longer: [[Walk.Move]] = []
    private var count = 0

    private func walk(_ kind: Walk.Kind, upTo longest: Int) async throws {
        StubURLProtocol.asyncHandler = { await WalkServer.answer($0) }
        longer = [[]]
        var counts: [Int] = []
        for length in 0...longest {
            (open, longer) = (longer, [])
            counts.append(open.count)
            // Each mostly waits, so many go side by side.
            let walkers = (0..<24).map { _ in
                Task { await self.walkOn(kind, isLongest: length == longest) }
            }
            for walker in walkers { await walker.value }
        }
        print("[walk] \(kind): \(counts) orders of 0 to \(longest) moves")
        XCTAssertEqual(counts.reduce(0, +), count)
        XCTAssertGreaterThan(count, 1000)
    }

    private func walkOn(_ kind: Walk.Kind, isLongest: Bool) async {
        while let moves = open.popLast() {
            let (next, problems) = await Walk(kind).go(moves)
            count += 1
            if !isLongest { longer += next.map { moves + [$0] } }
            if !problems.isEmpty {
                XCTFail(moves.map(\.rawValue).joined(separator: ", ") + ": "
                        + problems.joined(separator: "; "))
            }
        }
    }
}

/// One order of moves, on a device, a server and a system of its own.
@MainActor
private final class Walk {
    enum Kind { case asked, unasked }

    enum Move: String, CaseIterable {
        case leave, timeUp = "time is up", back
        case lineBreaks = "line breaks", lineIsBack = "line is back"
        case answer, fail
        case arrive, end = "ended and started"
        case stop, delete
    }

    private static let leaf = "mine"
    private static let volumes = [(path: leaf, pages: 3)]

    private let kind: Kind
    private let server: WalkServer
    private let transfers = StubTransfers()
    private var harness: KeepingHarness
    private var past: [KeepingHarness] = []
    private var isAway = false
    /// What the server had answered when the app last came to the screen.
    private var answeredBefore = 0
    /// The user does not want it any more, since so many requests.
    private var given: (up: String, requests: Int)?
    private var told: [String?] = []
    private var problems: [String] = []

    init(_ kind: Kind) {
        self.kind = kind
        harness = KeepingHarness(Self.volumes, transfers: transfers, isServed: false)
        server = WalkServer(host: harness.host, volumes: Self.volumes)
        listen()
    }

    private func listen() {
        harness.offline.mayTell = { [weak self] _ in
            // Its words are there once this turn is over.
            Task { @MainActor in self?.told.append(self?.harness.offline.toast) }
            return true
        }
    }

    /// Makes the moves and says which could come next. Then the app is on the
    /// screen with a server that answers, and all must end well.
    func go(_ moves: [Move]) async -> (next: [Move], problems: [String]) {
        harness.showEverything()
        switch kind {
        case .asked:
            harness.device.isExpensive = true
            harness.offline.download(path: Self.leaf, leaves: [Self.leaf])
        case .unasked:
            harness.read(Self.leaf, of: 3, at: 1000)
            await harness.library.load()
        }
        await rest()
        for move in moves where canCome(move) {
            let mayFail = isFailure(move), before = failures
            await make(move)
            await rest()
            await look(after: move)
            if failures > before, !mayFail {
                problems.append("\(move.rawValue) ended it, and it must go on")
            }
        }
        let next = Move.allCases.filter(canCome)
        await finish()
        harness.close()
        for gone in past { gone.close() }
        server.close()
        return (next, problems)
    }

    /// Whether this may end a download: a request fails while somebody looks
    /// at the app, and the server has answered since they do. What fails
    /// while the app is away, or before the first answer after that, comes
    /// from the app having been away.
    private func isFailure(_ move: Move) -> Bool {
        (move == .fail || move == .lineBreaks) && !isAway && server.answered > answeredBefore
    }

    private var failures: Int { told.filter { $0 == "DL失敗" }.count }

    private func canCome(_ move: Move) -> Bool {
        let offline = harness.offline
        switch move {
        case .leave: return !isAway
        case .timeUp: return isAway && harness.time.isRunning
        case .back, .end: return isAway
        case .lineBreaks: return server.isReachable
        case .lineIsBack: return !server.isReachable
        case .answer, .fail: return !server.held.isEmpty
        case .arrive: return server.isReachable && !transfers.active.isEmpty
        case .stop: return kind == .asked && !isAway && !offline.downloading.isEmpty
        case .delete:
            return kind == .asked && !isAway && offline.downloading.isEmpty && given == nil
        }
    }

    private func make(_ move: Move) async {
        switch move {
        case .leave:
            isAway = true
            harness.time.left = 28
            harness.courier.leave()
        case .timeUp:
            harness.time.left = 4
        case .back:
            isAway = false
            answeredBefore = server.answered
            harness.courier.comeForward()
            // Whether the server is still there takes the app a while to
            // find out: until then it believes what was so when it left.
            await rest()
            harness.online.foregrounded()
        case .lineBreaks:
            server.isReachable = false
        case .lineIsBack:
            server.isReachable = true
            if !isAway { harness.online.retry() }
        case .answer: server.answerNext(200)
        case .fail: server.answerNext(503)
        case .arrive:
            guard let first = transfers.active.first else { return }
            try? transfers.end(first.number, status: 200)
        case .end:
            // Nothing of the old process moves any more.
            harness.isReady = false
            harness.time.left = 0
            harness.offline.flushPendingWrites()
            server.dropHeld()
            past.append(harness)
            harness = KeepingHarness(Self.volumes, like: harness, isOnScreen: false,
                                     transfers: transfers, isServed: false)
            harness.device.isExpensive = kind == .asked
            harness.showEverything()
            listen()
        case .stop:
            given = ("stopped", requests)
            harness.offline.stop(path: Self.leaf)
        case .delete:
            given = ("deleted", requests)
            harness.offline.delete(path: Self.leaf, leaves: [Self.leaf])
        }
    }

    private var requests: Int { server.asked + transfers.all.count }

    /// Until nothing moves without another move.
    private func rest() async {
        struct Sight: Equatable {
            var asked, held, started, cancelled, told: Int
            var state: OnlineStatusStore.State
            var isDownloading, isKeeping, hasTime: Bool
            var saved: Int?
        }
        var last: Sight?, still = 0
        for _ in 0..<400 where still < 4 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            let now = Sight(
                asked: server.asked, held: server.held.count, started: transfers.all.count,
                cancelled: transfers.cancelled, told: told.count, state: harness.online.state,
                isDownloading: !harness.offline.downloading.isEmpty,
                isKeeping: harness.keeper.isFetching, hasTime: harness.time.isRunning,
                saved: harness.offline.records[Self.leaf]?.cachedCount)
            // Somebody is about to ask, to answer or to hand over.
            let isBusy = now.state == .connecting
                || now.held == 0 && (now.hasTime || !isAway && (now.isDownloading || now.isKeeping))
            still = now == last && !isBusy ? still + 1 : 0
            last = now
        }
    }

    private func look(after move: Move) async {
        // The server hears a little late that nobody waits any more.
        let isApart = await eventually(within: 1) {
            Set(self.server.held).isDisjoint(with: self.transfers.active.map(\.page))
        }
        if !isApart { problems.append("after \(move.rawValue) a page is fetched twice at once") }
        let active = transfers.active.map(\.page)
        if Set(active).count != active.count {
            problems.append("after \(move.rawValue) a page is with the system twice")
        }
    }

    private func finish() async {
        let before = failures
        server.open()
        if isAway { await make(.back) } else { harness.online.retry() }
        if let given {
            await rest()
            if requests > given.requests { problems.append("\(given.up), it began by itself") }
            if given.up == "deleted", harness.offline.records[Self.leaf] != nil {
                problems.append("deleted, it is back")
            }
        } else {
            _ = await eventually {
                // Nobody is told that the volume waits after a failure.
                if self.kind == .unasked { self.harness.clock.advance(by: 60) }
                return self.harness.offline.downloading.isEmpty
                    && (self.harness.isWhole(Self.leaf) || self.failures > 0)
            }
            await rest()
            // `go` has looked at whether it may have failed until now.
            let isWhole = harness.isWhole(Self.leaf)
            if failures != (isWhole ? 0 : 1) || failures > before {
                problems.append("\(harness.files(Self.leaf).count) of 3 pages are here,"
                                + " a failure was told \(failures) times, the keeper is"
                                + " \(harness.keeper.isFetching ? "at it" : "idle"),"
                                + " and \(server.asked) pages were asked for")
            }
        }
        if !transfers.active.isEmpty { problems.append("the system still fetches") }
    }
}

/// Answers the requests of one walk: pages when the test says so.
private final class WalkServer: Sendable {
    private struct Held {
        let id: UUID
        let page: String
        let answer: CheckedContinuation<Int, Never>
    }
    private struct State {
        var isReachable = true
        var isOpen = false
        var asked = 0
        var answered = 0
        var held: [Held] = []
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let host: String
    private let answers: @Sendable (URLRequest) -> StubURLProtocol.Response

    private static let all = OSAllocatedUnfairLock(uncheckedState: [String: WalkServer]())

    @MainActor init(host: String, volumes: [(path: String, pages: Int)]) {
        self.host = host
        answers = KeepingHarness.answers(volumes)
        Self.all.withLockUnchecked { $0[host] = self }
    }

    func close() {
        dropHeld()
        Self.all.withLockUnchecked { $0[host] = nil }
    }

    /// The pages that were asked for and not answered yet.
    var held: [String] { state.withLockUnchecked { $0.held.map(\.page) } }
    /// How many pages the app has asked for.
    var asked: Int { state.withLockUnchecked { $0.asked } }
    /// How many lists and pages it was given.
    var answered: Int { state.withLockUnchecked { $0.answered } }

    /// Out of reach, whatever is out fails at once.
    var isReachable: Bool {
        get { state.withLockUnchecked { $0.isReachable } }
        set {
            state.withLockUnchecked { $0.isReachable = newValue }
            if !newValue { answerAll(503) }
        }
    }

    /// From now on every page is answered at once.
    func open() {
        state.withLockUnchecked { ($0.isReachable, $0.isOpen) = (true, true) }
        answerAll(200)
    }

    func answerNext(_ status: Int) {
        state.withLockUnchecked { $0.held.isEmpty ? nil : $0.held.removeFirst() }?
            .answer.resume(returning: status)
    }

    /// Those who asked are gone.
    func dropHeld() { answerAll(503) }

    private func answerAll(_ status: Int) {
        let all = state.withLockUnchecked { state in
            defer { state.held = [] }
            return state.held
        }
        for one in all { one.answer.resume(returning: status) }
    }

    static func answer(_ request: URLRequest) async -> StubURLProtocol.Response {
        let server = all.withLockUnchecked { $0[request.url?.host ?? ""] }
        return await server?.answer(request) ?? .init(status: 503, body: Data())
    }

    private func answer(_ request: URLRequest) async -> StubURLProtocol.Response {
        let path = request.url!.path
        let isPage = path.hasPrefix("/view/")
        let status = isPage ? await wait(String(path.dropFirst("/view/".count)))
            : isReachable ? 200 : 503
        guard status == 200 else { return .init(status: status, body: Data()) }
        if isPage || path == "/api/v1/images" { state.withLockUnchecked { $0.answered += 1 } }
        return answers(request)
    }

    private func wait(_ page: String) async -> Int {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                let atOnce: Int? = state.withLockUnchecked { state in
                    state.asked += 1
                    if !state.isReachable || Task.isCancelled { return 503 }
                    if state.isOpen { return 200 }
                    state.held.append(Held(id: id, page: page, answer: answer))
                    return nil
                }
                if let atOnce { answer.resume(returning: atOnce) }
            }
        } onCancel: {
            state.withLockUnchecked { state in
                state.held.firstIndex { $0.id == id }.map { state.held.remove(at: $0) }
            }?.answer.resume(returning: 503)
        }
    }
}
