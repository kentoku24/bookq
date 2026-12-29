import BookqCore
import Foundation
import SwiftUI

/// Dual-reader sync client — Swift port of viewer/pairClient.js +
/// pairController.js (server-ws plane only; the webrtc-dc upgrade is
/// deliberately absent).
///
/// Lifecycle: idle → connecting → waiting(leader)/pending(follower) →
/// paired (phase from STATE drives the reader) → ended. RESUME rebinds a
/// member within the server's 300s window; nothing is ever replayed.
///
/// The line and the pair are two things. Losing the line (`hangUp`) keeps
/// the seat, the last STATE and the page; they go (`clearPair`) only when
/// the pair is over or another one begins.
protocol PairTransporting: Actor {
    func connect(url: URL, token: String?) -> AsyncStream<PairSocket.Event>
    /// Pre-encoded JSON text — wire frames are regular JSON (canonical
    /// encoding is only for manifest digest, never for transport).
    func send(_ text: String) async throws
    func closeSocket()
}

extension PairSocket: PairTransporting {}

enum PairError: LocalizedError, @unchecked Sendable {
    case rejected(reason: String, snapshot: [String: Any]?)
    case disconnected
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .rejected(let r, _): return "rejected: \(r)"
        case .disconnected: return "disconnected"
        case .malformed(let m): return m
        }
    }
}

@MainActor
final class PairStore: ObservableObject {
    enum Status: Equatable {
        case idle
        case connecting
        case waiting        // leader holds the join code
        case pending        // follower awaiting leader approval
        case paired         // session bound — `phase` carries the rest
        case ended(reason: String)
    }

    // MARK: - Published surface

    @Published private(set) var status: Status = .idle
    @Published private(set) var member: Member?
    @Published private(set) var code: String?
    @Published private(set) var joinRequest: (memberId: String, name: String)?
    @Published private(set) var lastState: PairSnapshot?
    @Published private(set) var manifest: PairManifest?
    @Published private(set) var projection: PairProjection?
    @Published private(set) var errorText: String?
    @Published private(set) var endReason: String?
    /// Live guest bearer for the leader QR — never persisted; RESUME
    /// rebinds receive the current grant inside the invitation object.
    @Published private(set) var guestToken: String?
    @Published private(set) var invite: PairInvitation?
    @Published private(set) var memberEpoch = 0

    struct Member: Codable, Equatable {
        var sessionId: String
        var memberId: String
        var role: String        // "leader" | "follower"
        var resumeToken: String
        var trust: String?      // member | guest — immutable after admission
        /// In the saved copy only: when the line was lost, or the app left
        /// the screen. nil: it was in use when last saved.
        var lostAt: TimeInterval?
    }

    var paired: Bool {
        guard case .paired = status, let s = lastState else { return false }
        return s.phase != .waiting
    }
    var role: PairRole? { member.flatMap { PairRole(rawValue: $0.role) } }
    var phase: PairPhase? { lastState?.phase }
    var bound: Bool { member != nil && status != .idle && status != .connecting }
    /// The pair stands, but this device has no line to the server.
    var isReconnecting: Bool { member != nil && status == .connecting }
    /// The line stands and has said where the pair is. Between RESUME and
    /// the STATE after it, what is known is still from the old line.
    var isLive: Bool { bound && isCurrent }
    /// A work has been opened in this pair.
    var hasBook: Bool { (lastState?.manifestVersion ?? 0) > 0 }
    /// This device decides which work both read — also while it reconnects.
    var leadsBook: Bool {
        role == .leader && (paired || (isReconnecting && phase != .waiting))
    }
    /// There is a seat to give up: in use, or saved by an earlier launch.
    var hasSeat: Bool { member != nil || credStore != nil }

    // MARK: - The shared reader on this device

    /// Where the book stood when the user closed its reader; nil while the
    /// reader may show.
    @Published private(set) var closedMark: PairBookMark?
    /// Set by the presentation: a solo reader covers the shared one.
    @Published var soloReaderIsUp = false {
        didSet { noteReader() }
    }
    /// Follower only: the shared reader was on screen when the pair was last
    /// whole. Only then does a cut turn it black; whoever had their own book
    /// or the shelf comes back to the shelf.
    @Published private var readerWasUp = false
    /// The folder of the chapter both are in — kept while the leader looks
    /// for another work, when there is no page to show.
    @Published private(set) var sharedFolder: String?
    /// The leader went to look for another work, and has closed the reader for
    /// that. The server forgets it when the app goes to the background, so it
    /// is said again on the way back.
    @Published private(set) var isBrowsing = false
    /// The server has to be told again, by `sayBrowsing`.
    private var browsingIsForgotten = false
    /// The leader's way back to the reader, until the server has answered:
    /// what it says of browsing before that is out of date.
    private var reopening: UUID?
    /// The last OPEN_WORK, until it is known what became of it, and whether
    /// the server has begun to load the work.
    private var pick: (requestId: String, isLoading: Bool)?

    /// The shared reader wants the screen. For the follower it waits while
    /// the pair is cut, unless it was there already.
    var readerIsOpen: Bool {
        readerIsWanted && (role != .follower || isWhole || readerWasUp)
    }

    /// A leader looking for the next work needs the shelf.
    private var readerIsWanted: Bool {
        closedMark == nil && PairReaderGate.presents(phase)
            && !(role == .leader && phase == .selecting && hasBook)
    }

    /// To the follower: its own line stands, and the leader is there.
    private var isWhole: Bool { isLive && leaderIsHere }

    /// The follower sees nothing while the pair is cut.
    var isBlackedOut: Bool {
        role == .follower && readerIsOpen && !soloReaderIsUp && !isWhole
    }

    /// To be called whenever `readerIsWanted` or `soloReaderIsUp` may have
    /// changed.
    private func noteReader() {
        let isUp = role == .follower && readerIsWanted && !soloReaderIsUp
        if readerWasUp != isUp, isWhole || !isUp { readerWasUp = isUp }
    }

    var leaderIsHere: Bool {
        presence.values.first { $0.role == .leader }?.status == "active"
    }

    /// Whether the book can be moved from here. `mayMove` is the app's say:
    /// not while this device does not show the page.
    var canMove: Bool {
        isLive && phase == .reading && !isBlackedOut && mayMove?() != false
    }

    /// Peer display info (the other member in presence).
    var peer: PairPresenceEntry? {
        guard let m = member, lastState != nil else { return nil }
        return presence.first { $0.key != m.memberId }?.value
    }
    /// Member id backing `peer` — needed for member-scoped KICK.
    var peerId: String? {
        guard let m = member, lastState != nil else { return nil }
        return presence.first { $0.key != m.memberId }?.key
    }
    @Published private(set) var presence: [String: PairPresenceEntry] = [:]

    // MARK: - Wiring

    private let transportFactory: () -> PairTransporting
    private let urlProvider: () -> URL?
    private let tokenProvider: () -> String?
    /// Leader bootstrap / openWork initial-page resolution: the folder,
    /// and whether to start at its first page instead of the saved one.
    var openWorkResolver: ((String, Bool) async -> PairPageRef?)?
    /// Folder a hidden-root check must veto before it reaches the wire.
    var visibilityBlocks: ((String) -> Bool)?
    var mayMove: (() -> Bool)?
    /// The first STATE after an entry or a RESUME has arrived.
    var onLive: (() -> Void)?
    /// The pair is over, and not because this device left it. `wasLive` is
    /// false for a pair of an earlier launch that could not be taken up.
    var onEnded: ((_ reason: String, _ wasLive: Bool) -> Void)?
    /// This device left the pair, or put it aside.
    var onLeft: (() -> Void)?
    /// The server refused the sign-in; the next try needs a fresh one.
    var renewToken: (() async -> Void)?
    /// Leader bootstrap: which work to share when paired with no manifest.
    var bootstrapWork: (() async -> (folder: String, page: PairPageRef)?)?

    private var transport: PairTransporting?
    private var eventTask: Task<Void, Never>?
    private var linkGen = 0
    private var pending: [String: CheckedContinuation<Void, Error>] = [:]

    /// The last frame handed to the line. The next one waits for it, so
    /// frames go out in the order they were asked for.
    private var lastSend: Task<Void, Never>?
    @Published private var isCurrent = false

    // protocol mirrors (pairClient.js _seen/_applied/_readyFor)
    private var seen = (epoch: -1, rev: -1)
    private var applied = (epoch: -1, rev: -1)
    private var seenMv = 0
    private var readyFor: String?
    private var manifestMV: Int?
    private var manifestEpoch: Int?
    private var chunks: (key: String, digest: String, count: Int,
                         parts: [String?], got: Int,
                         epoch: Int, mv: Int)?
    private var appliedPending: [Int: String] = [:]   // revision -> requestId

    // reconnect machine
    private var offlineSince: TimeInterval?
    private var retryCount = 0
    private var retryTask: Task<Void, Never>?
    private var windowTask: Task<Void, Never>?
    /// Follower only: since when the leader has been away.
    private var leaderAwaySince: TimeInterval?
    /// The server numbers every STATE, and makes one for each coming and
    /// going. A leader who came back and left again while this device had no
    /// line made two, on top of the two this device makes by losing its line
    /// and taking it up again. Three mean something else went unheard, such
    /// as this device's own last word before it slept.
    private static let statesOfAReturn = 4
    private var leaderTask: Task<Void, Never>?
    private var entryTask: Task<Void, Never>?
    private var livenessTask: Task<Void, Never>?
    private var lastRx = -TimeInterval.infinity
    /// 4 missed server PINGs — a black-holed path.
    private static let quietLimit: TimeInterval = 20
    private var attemptingResume = false
    private var entryType: String?
    private var entryPayload: [String: Any] = [:]
    private let resumeWindow: TimeInterval
    private var bootstrapTried = false
    private var pickSeq = 0
    private var suspended = false
    private var inBackground = false
    /// `leave()` came before the entry's ACK: the server cannot take a LEAVE
    /// from a member it has not bound yet, so it follows the ACK.
    private var leavesOnceBound = false

    private let clock: PairClock
    /// 0..<1, spreads the retries.
    private let random: () -> Double

    private let persistKey: () -> String
    /// The key the seat in hand was saved under. A sign-out or a server
    /// switch changes `persistKey` before the pair hears of it.
    private var seatKey: String?
    private var credStore: Member? {
        get {
            guard let data = UserDefaults.standard.data(forKey: savedMemberKey),
                  let m = try? JSONDecoder().decode(Member.self, from: data)
            else { return nil }
            // The server has let that one go.
            if let lostAt = m.lostAt, isOver(lostAt) { return nil }
            return m
        }
        set {
            let key = savedMemberKey
            if let n = newValue, let d = try? JSONEncoder().encode(n) {
                seatKey = key
                UserDefaults.standard.set(d, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
    /// Saves the seat, with the time its 300 s count from should the app
    /// not come back to it.
    private func saveSeat() {
        guard var seat = member else { return }
        seat.lostAt = offlineSince ?? (inBackground ? clock.now() : nil)
        credStore = seat
    }
    /// The UserDefaults key the seat is kept under.
    var savedMemberKey: String { seatKey ?? persistKey() }

    /// Where a seat is saved for one account on one server ("host|email").
    nonisolated static func storageKey(scope: String) -> String {
        "bookq.pairSync.v2.\(scope)"
    }

    init(url: @escaping () -> URL?, token: @escaping () -> String?,
         transportFactory: @escaping () -> PairTransporting = { PairSocket() },
         persistKey: @escaping () -> String = { PairStore.storageKey(scope: "anon|anon") },
         resumeWindow: TimeInterval = 300,
         clock: PairClock = .live,
         random: @escaping () -> Double = { .random(in: 0..<1) }) {
        self.urlProvider = url
        self.tokenProvider = token
        self.transportFactory = transportFactory
        self.persistKey = persistKey
        self.resumeWindow = resumeWindow
        self.clock = clock
        self.random = random
    }

    // MARK: - Entry ops

    /// `bootResume` was asked for in the background.
    private var bootResumeWaits = false

    /// Silent boot resume (web boot()): adopt persisted creds if any. Asked
    /// for whenever the server may be in reach — launch, sign-in, back
    /// online — and done once.
    func bootResume() {
        // Nobody reads in the background.
        bootResumeWaits = inBackground
        guard !inBackground, status == .idle, member == nil else { return }
        guard var seat = credStore else {
            credStore = nil
            return
        }
        let now = clock.now()
        offlineSince = min(seat.lostAt ?? now, now)
        seat.lostAt = nil
        seatKey = savedMemberKey
        member = seat
        saveSeat()
        status = .connecting
        armWindow()
        takeLineUp()
    }

    func create() async throws {
        try await entry(.create, type: "CREATE", payload: [:], sessionId: nil)
    }

    func join(code: String) async throws {
        guard code.range(of: #"^\d{6}$"#, options: .regularExpression) != nil else {
            throw PairError.malformed("code must be 6 digits")
        }
        try await entry(.join, type: "JOIN", payload: ["code": code], sessionId: nil)
    }

    /// `pick` = matched memberId hint (web "この端末と同期" entry point).
    func match(pick: String? = nil) async throws {
        var payload: [String: Any] = [:]
        if let pick { payload["pick"] = pick }
        try await entry(.match, type: "MATCH", payload: payload,
                        sessionId: nil)
    }

    func resume() async throws {
        guard var creds = member ?? credStore else {
            finishEnded(reason: "credentials_lost"); return
        }
        creds.lostAt = nil
        if offlineSince == nil {
            offlineSince = clock.now()
            armWindow()
        }
        if seatKey == nil { seatKey = persistKey() }
        try await entry(.resume, type: "RESUME", payload: Self.resumePayload(creds),
                        sessionId: creds.sessionId, memberOverride: creds)
    }

    static func resumePayload(_ seat: Member) -> [String: Any] {
        withLifecycleFeature(["memberId": seat.memberId, "resumeToken": seat.resumeToken])
    }

    private enum EntryMode { case create, join, match, resume }

    private func entry(_ mode: EntryMode, type: String,
                       payload: [String: Any], sessionId: String?,
                       memberOverride: Member? = nil) async throws {
        if mode != .resume {
            // Leave politely first, then reset (web _leaveBound + _teardownLink).
            if bound { _ = try? await sendRequest("LEAVE", payload: [:]) }
            else if isReconnecting { leave() }
            clearPair()
        }
        hangUp()
        attemptingResume = (mode == .resume)
        if let mo = memberOverride { member = mo }
        entryType = type
        entryPayload = Self.withLifecycleFeature(payload)
        status = .connecting
        openSocket()
        guard transport != nil else { throw PairError.disconnected }
        // The entry request is sent from onHello; ACK/REJECT resolves it.
        try await withCheckedThrowingContinuation { cont in
            entryCont = cont
            armEntryTimeout()
        }
    }

    private var entryCont: CheckedContinuation<Void, Error>?
    private var relayEpoch: String?
    private var memberEpochSeen = false

    private static func withLifecycleFeature(_ payload: [String: Any]) -> [String: Any] {
        var out = payload
        var features = payload["features"] as? [String] ?? []
        if !features.contains("pair-lifecycle-v1") {
            features.append("pair-lifecycle-v1")
        }
        out["features"] = features
        return out
    }

    /// An entry that is not answered within 10 s has no line.
    private func armEntryTimeout() {
        entryTask?.cancel()
        entryTask = Task { [weak self, clock, gen = linkGen] in
            guard (try? await clock.sleep(10)) != nil else { return }
            guard let self, gen == self.linkGen, self.status == .connecting else { return }
            self.linkDead()
        }
    }

    // MARK: - Socket lifecycle

    private func openSocket() {
        linkGen += 1
        guard let url = urlProvider() else {
            finishEnded(reason: "error"); return
        }
        let t = transportFactory()
        transport = t
        let token = tokenProvider()
        let gen = linkGen
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            let stream = await t.connect(url: url, token: token)
            guard let self else { return }
            for await ev in stream {
                guard !Task.isCancelled else { return }
                self.handle(ev, gen: gen)
            }
        }
    }

    private func handle(_ ev: PairSocket.Event, gen: Int) {
        guard gen == linkGen else { return }
        switch ev {
        case .open:
            break
        case .frame(let text):
            lastRx = clock.now(); armLiveness()
            guard let data = text.data(using: .utf8),
                  let f = (try? JSONSerialization.jsonObject(with: data))
                          as? [String: Any]
            else { return }   // undecodable — drop, link stays up
            dispatch(f)
        case .closed(let code, _):
            if code == PairSocket.signInExpired { Task { await renewToken?() } }
            linkDead()
        case .failed:
            linkDead()
        }
    }

    private func armLiveness() {
        livenessTask?.cancel()
        livenessTask = Task { [weak self, clock] in
            guard (try? await clock.sleep(Self.quietLimit)) != nil, let self else { return }
            if self.isQuiet { self.linkDead() }
        }
    }

    private var isQuiet: Bool { clock.now() - lastRx >= Self.quietLimit }

    /// The line is gone. The seat is kept for `resumeWindow`, and so is what
    /// is on screen; only the line is made anew.
    private func linkDead() {
        // A stopped process hears of a loss when it wakes up, long after it
        // happened: the last frame is the last time the line was good.
        lineLost(at: inBackground && isQuiet ? lastRx : clock.now())
        scheduleRetry()
    }

    private func lineLost(at time: TimeInterval) {
        hangUp()
        guard member != nil else {
            status = .idle
            return
        }
        if offlineSince == nil {
            offlineSince = time
            armWindow()
            saveSeat()
        }
        status = .connecting
    }

    /// What is left of the 300 s that began at `start`.
    private func left(since start: TimeInterval) -> TimeInterval {
        start + resumeWindow - clock.now()
    }

    /// A millisecond of grace: the sum of two times is not exact.
    private func isOver(_ start: TimeInterval) -> Bool { left(since: start) <= 0.001 }

    /// Does `end` when the 300 s that began at `start` are over. A sleep
    /// stands still with the device: who comes back on screen asks again.
    private func whenOver(_ start: TimeInterval,
                          _ end: @escaping @MainActor (PairStore) -> Void) -> Task<Void, Never> {
        Task { [weak self, clock] in
            while let left = self?.left(since: start), left > 0.001 {
                guard (try? await clock.sleep(left)) != nil else { return }
            }
            guard !Task.isCancelled, let self else { return }
            end(self)
        }
    }

    /// Ends the pair when the server lets the seat go, whatever the retries
    /// are doing then.
    private func armWindow() {
        windowTask?.cancel()
        guard let offlineSince else { return }
        windowTask = whenOver(offlineSince) { $0.finishEnded(reason: "resume_expired") }
    }

    /// A leader on the web or on Android who only leaves the screen keeps
    /// the line, and so the seat: the server would never end that pair. The
    /// follower gives it up after the same 300 s, whatever is on its screen
    /// — as the server does when a leader's line is gone.
    private func watchLeader() {
        leaderTask?.cancel(); leaderTask = nil
        // Without a line there is no telling; the next STATE says.
        guard isLive else { return }
        guard role == .follower, paired, !leaderIsHere else {
            leaderAwaySince = nil
            return
        }
        let since = leaderAwaySince ?? clock.now()
        leaderAwaySince = since
        if isOver(since) {
            giveLeaderUp()
        } else {
            leaderTask = whenOver(since) { $0.giveLeaderUp() }
        }
    }

    private func giveLeaderUp() {
        giveSeatBack()
        finishEnded(reason: "resume_expired")
    }

    private func scheduleRetry() {
        retryTask?.cancel(); retryTask = nil
        // Nobody reads in the background; `comeBack` takes the line up again.
        guard member != nil, !inBackground else { return }
        let pause = [0.5, 1.0, 2.0, 5.0][min(retryCount, 3)] + random() * 0.5
        retryCount += 1
        let due = clock.now() + pause
        retryTask = Task { [weak self, clock] in
            guard (try? await clock.sleep(max(due - clock.now(), 0))) != nil,
                  let self else { return }
            self.takeLineUp()
        }
    }

    /// In a task of its own: `entry` cancels the retry that got here.
    private func takeLineUp() {
        Task {
            // The seat may have run out in this very moment.
            guard member != nil else { return }
            try? await resume()
        }
    }

    /// Lets go of the line. Whoever waits for an answer gets none; nothing
    /// is replayed (§3.5).
    private func hangUp() {
        linkGen += 1
        isCurrent = false
        eventTask?.cancel(); eventTask = nil
        entryTask?.cancel(); entryTask = nil
        livenessTask?.cancel(); livenessTask = nil
        retryTask?.cancel(); retryTask = nil
        leaderTask?.cancel(); leaderTask = nil
        let t = transport; transport = nil
        if let t { Task { await t.closeSocket() } }
        lastSend = nil
        for (_, c) in pending { c.resume(throwing: PairError.disconnected) }
        pending.removeAll()
        // A superseding entry must release the in-flight entry waiter —
        // nilling it leaks the awaiting create()/join() forever.
        entryCont?.resume(throwing: PairError.disconnected)
        entryCont = nil
        joinRequest = nil
        relayEpoch = nil
        readyFor = nil; chunks = nil
        appliedPending = [:]
        attemptingResume = false
        leavesOnceBound = false
        reopening = nil
        // Whether it got there or not, the next line knows.
        pick?.isLoading = true
    }

    /// Forgets the pair: it is over, or another one begins.
    private func clearPair() {
        windowTask?.cancel(); windowTask = nil
        member = nil; code = nil
        seatKey = nil
        guestToken = nil; invite = nil
        memberEpoch = 0; memberEpochSeen = false
        lastState = nil; manifest = nil; projection = nil
        presence = [:]
        seen = (-1, -1); applied = (-1, -1); seenMv = 0
        manifestMV = nil; manifestEpoch = nil
        offlineSince = nil; retryCount = 0
        leaderAwaySince = nil
        bootstrapTried = false
        suspended = inBackground
        sharedFolder = nil
        closedMark = nil
        isBrowsing = false
        browsingIsForgotten = false
        pick = nil
        readerWasUp = false
    }

    // MARK: - Frame dispatch (inbound)

    private func dispatch(_ f: [String: Any]) {
        guard (f["v"] as? Int) == 1 else {
            finishEnded(reason: "incompatible"); return
        }
        switch f["type"] as? String {
        case "HELLO": onHello()
        case "PING":
            sendRaw(["v": 1, "type": "PONG", "seq": f["seq"] ?? NSNull()])
        case "PONG": break
        case "ACK": onAck(f)
        case "REJECT": onReject(f)
        case "JOIN_REQUEST":
            joinRequest = (memberId: f["memberId"] as? String ?? "",
                           name: f["name"] as? String ?? "")
            // Auto-approve (pairController parity): one APPROVE per request.
            Task { try? await approve() }
        case "JOIN_CANCEL":
            joinRequest = nil
        case "STATE": onState(f)
        case "MEMBER_EPOCH": onMemberEpoch(f)
        case "INVITE": onInvite(f)
        case "MANIFEST": onManifest(f)
        case "APPLIED":
            if let rev = f["revision"] as? Int,
               let rid = f["requestId"] as? String {
                appliedPending[rev] = rid
            }
        case "END":
            let reason = f["reason"] as? String ?? "session_lost"
            finishEnded(reason: reason == "shutdown" ? "session_lost" : reason)
        case "ERROR":
            errorText = f["code"] as? String ?? "error"
            // About the work that was loading, if one was.
            if pick?.isLoading == true { pickFailed() }
        case "SIGNAL", "UI_SYNC", "TRANSPORT_STATE":
            break   // webrtc-dc / mirrored-browse not implemented
        default: break
        }
    }

    private func onHello() {
        guard let cont = entryCont, let type = entryType else { return }
        let req = envelope(type: type, payload: entryPayload,
                           sessionId: member?.sessionId)
        pending[req.requestId] = cont
        entryCont = nil
        sendReq(req)
    }

    // MARK: - Requests

    /// requestId + pre-encoded frame text — Sendable so it can cross
    /// into the send Task without dragging `[String: Any]` along.
    struct OutRequest: Sendable {
        var requestId: String
        var text: String
    }

    private static var ridSeq = 0
    private static func rid() -> String {
        ridSeq += 1
        return "r\(ridSeq)\(Int.random(in: 0..<2176782336).radix36)"
    }

    private func envelope(type: String, payload: [String: Any],
                          sessionId: String? = nil,
                          workEpoch: Int? = nil, baseRevision: Int? = nil) -> OutRequest {
        Self.wireRequest(type, payload: withRelayEpoch(type: type, payload: payload),
                         sessionId: sessionId ?? member?.sessionId,
                         workEpoch: workEpoch ?? max(seen.epoch, 0),
                         baseRevision: baseRevision ?? max(seen.rev, 0))
    }

    static func wireRequest(_ type: String, payload: [String: Any], sessionId: String?,
                            workEpoch: Int = 0, baseRevision: Int = 0) -> OutRequest {
        let requestId = rid()
        let f: [String: Any] = [
            "v": 1, "requestId": requestId,
            "sessionId": sessionId ?? NSNull(),
            "workEpoch": workEpoch, "baseRevision": baseRevision,
            "type": type, "payload": payload,
        ]
        let d = (try? JSONSerialization.data(withJSONObject: f)) ?? Data()
        return OutRequest(requestId: requestId,
                          text: String(decoding: d, as: UTF8.self))
    }

    /// relayEpoch rides only the sequenced data-plane op set. Control
    /// frames and lifecycle operations must never gain relay authority.
    private func withRelayEpoch(type: String, payload: [String: Any]) -> [String: Any] {
        let sequenced: Set<String> = [
            "TURN", "GOTO", "SET_OFFSET", "SWAP_SIDES",
            "OPEN_WORK", "READY", "APPLIED",
        ]
        guard let relayEpoch, sequenced.contains(type) else { return payload }
        var out = payload
        out["relayEpoch"] = relayEpoch
        return out
    }

    /// Send a session-bound request; resolves with ACK data or throws
    /// PairError.rejected/disconnected.
    func sendRequest(_ type: String, payload: [String: Any],
                     workEpoch: Int? = nil,
                     baseRevision: Int? = nil) async throws {
        guard transport != nil else { throw PairError.disconnected }
        let req = envelope(type: type, payload: payload,
                           workEpoch: workEpoch, baseRevision: baseRevision)
        try await withCheckedThrowingContinuation { cont in
            pending[req.requestId] = cont
            enqueue(req.text) { [weak self] error in
                self?.pending.removeValue(forKey: req.requestId)?.resume(throwing: error)
            }
        }
    }

    private func enqueue(_ text: String, failed: ((Error) -> Void)? = nil) {
        guard let t = transport else { return }
        lastSend = Task { [before = lastSend] in
            await before?.value
            do { try await t.send(text) } catch { failed?(error) }
        }
    }

    private func onAck(_ f: [String: Any]) {
        guard let rid = f["requestId"] as? String else { return }
        if rid == pick?.requestId { pick?.isLoading = true }
        guard let cont = pending.removeValue(forKey: rid) else { return }
        let data = f["data"] as? [String: Any] ?? [:]
        bindFromAck(data, requestType: f["request"] as? String)
        cont.resume(returning: ())
    }

    private func onReject(_ f: [String: Any]) {
        let reason = f["reason"] as? String ?? "malformed"
        let rid = f["requestId"] as? String
        let cont = rid.flatMap { pending.removeValue(forKey: $0) }
        // An unbound member means this reject answers the entry request.
        let wasEntry = cont != nil && member == nil && !attemptingResume
        // reject + latest snapshot (§3.4): adopt committed state verbatim.
        if let snap = f["snapshot"] as? [String: Any] {
            adoptSnapshot(snap)
        }
        if let rid, rid == pick?.requestId { pickFailed() }
        if attemptingResume {
            // RESUME rejects: resume_in_use → retry, others → terminal.
            switch reason {
            case "resume_in_use":
                cont?.resume(throwing: PairError.rejected(reason: reason, snapshot: nil))
                linkDead()
            case "bad_resume":
                cont?.resume(throwing: PairError.rejected(reason: reason, snapshot: nil))
                finishEnded(reason: "session_lost")
            default:
                cont?.resume(throwing: PairError.rejected(reason: reason, snapshot: nil))
                finishEnded(reason: reason)
            }
            return
        }
        cont?.resume(throwing: PairError.rejected(
            reason: reason, snapshot: f["snapshot"] as? [String: Any]))
        if wasEntry {
            // Dead-end entry (bad code etc.) — don't hold the socket.
            errorText = reason
            hangUp()
            clearPair()
            status = .idle
        }
    }

    private func bindFromAck(_ d: [String: Any], requestType: String?) {
        guard let sid = d["sessionId"] as? String,
              let mid = d["memberId"] as? String,
              let role = d["role"] as? String,
              let tok = d["resumeToken"] as? String else { return }
        // MATCH ambiguous: no bind fields — caller handles candidates.
        if d["ambiguous"] as? Bool == true { return }
        member = Member(sessionId: sid, memberId: mid, role: role,
                        resumeToken: tok, trust: d["trust"] as? String)
        if let c = d["code"] as? String { code = c }
        if let gt = d["guestToken"] as? String { guestToken = gt }
        if let inv = d["invite"] as? [String: Any],
           let parsed = parseInvitation(inv) {
            adoptInvite(parsed)
        }
        readyFor = nil
        retryCount = 0; offlineSince = nil; attemptingResume = false
        windowTask?.cancel(); windowTask = nil
        entryTask?.cancel(); entryTask = nil
        saveSeat()
        if phase == .waiting {
            // Back in a pair that nobody has joined yet.
            status = member?.role == "leader" ? .waiting : .pending
        } else {
            // JOIN binds a *pending* candidate — paired only once the leader's
            // APPROVE lands and STATE shows both members active.
            status = (requestType == "JOIN") ? .pending : .paired
        }
        if leavesOnceBound {
            leave()
        } else if requestType == "RESUME", suspended {
            // The server re-marks a resumed member 'active' — a locally
            // asserted suspension must be re-sent or the session un-pauses
            // for a member nobody can see.
            setActivity("suspended")
        }
    }

    // MARK: - Invitation / member-epoch lifecycle

    private func parseInvitation(_ v: [String: Any]) -> PairInvitation? {
        guard let epoch = v["inviteEpoch"] as? Int, epoch >= 1,
              let version = v["inviteVersion"] as? Int, version >= 1,
              let expires = v["expiresInSec"] as? Int,
              let state = v["state"] as? String,
              v.keys.contains("code"), v.keys.contains("guestToken") else {
            return nil
        }
        switch state {
        case "open":
            guard let code = v["code"] as? String, !code.isEmpty,
                  let token = v["guestToken"] as? String, !token.isEmpty else {
                return nil
            }
            return PairInvitation(inviteEpoch: epoch, inviteVersion: version,
                                  state: state, code: code,
                                  expiresInSec: expires, guestToken: token)
        case "pending", "closed", "none":
            guard v["code"] is NSNull, v["guestToken"] is NSNull else {
                return nil
            }
            return PairInvitation(inviteEpoch: epoch, inviteVersion: version,
                                  state: state, code: nil,
                                  expiresInSec: expires, guestToken: nil)
        default:
            return nil
        }
    }

    private func adoptInvite(_ inv: PairInvitation) {
        // inviteVersion is the distributed-state fence across generations;
        // a newer secret generation in an older state version is still stale.
        if let cur = invite, inv.inviteVersion <= cur.inviteVersion { return }
        invite = inv
        if inv.state == "open" {
            code = inv.code
            guestToken = inv.guestToken
        } else {
            code = nil
            guestToken = nil
        }
    }

    private func onInvite(_ f: [String: Any]) {
        if let m = member, let sid = f["sessionId"] as? String,
           sid != m.sessionId { return }
        guard let inv = f["invite"] as? [String: Any],
              let parsed = parseInvitation(inv) else { return }
        adoptInvite(parsed)
    }

    private func onMemberEpoch(_ f: [String: Any]) {
        if let m = member, let sid = f["sessionId"] as? String,
           sid != m.sessionId { return }
        memberEpochSeen = true
        if let epoch = f["memberEpoch"] as? Int, epoch >= memberEpoch {
            if epoch > memberEpoch { relayEpoch = nil }
            memberEpoch = epoch
        }
        if f["relayEpoch"] is NSNull {
            relayEpoch = nil
        } else if let relay = f["relayEpoch"] as? String, !relay.isEmpty {
            relayEpoch = relay
        }
    }

    // MARK: - STATE / MANIFEST / projection

    private func adoptSnapshot(_ snap: [String: Any]) {
        var pseudo: [String: Any] = [
            "v": 1, "type": "STATE",
            "sessionId": snap["sessionId"] ?? member?.sessionId ?? NSNull(),
            "revision": snap["revision"] ?? 0,
            "workEpoch": snap["workEpoch"] ?? 0,
            "manifestVersion": snap["manifestVersion"] ?? 0,
            "phase": snap["phase"] ?? "waiting",
            "spreadId": snap["spreadId"] ?? NSNull(),
            "offset": snap["offset"] ?? 0,
            "leaderSide": snap["leaderSide"] ?? "left",
            "presence": snap["presence"] ?? [String: Any](),
            "dataPlane": snap["dataPlane"] ?? "server-ws",
        ]
        if let me = snap["memberEpoch"] { pseudo["memberEpoch"] = me }
        onState(pseudo)
    }

    private func onState(_ f: [String: Any]) {
        guard let rev = f["revision"] as? Int,
              let epoch = f["workEpoch"] as? Int else { return }
        if let m = member, let sid = f["sessionId"] as? String,
           sid != m.sessionId { return }
        if let me = f["memberEpoch"] as? Int {
            // STATE/reject snapshots carry the same fence as the ordered
            // MEMBER_EPOCH unicast. A missed or reordered fast-path frame
            // must not leave a stale relay epoch trusted.
            memberEpochSeen = true
            if me > memberEpoch {
                memberEpoch = me
                relayEpoch = nil
            }
        }
        let newer = epoch > seen.epoch || (epoch == seen.epoch && rev > seen.rev)
        guard newer else { return }   // dup / out-of-order
        // Not known to have been away all along: better too late than too early.
        if !isCurrent, epoch != seen.epoch || rev - seen.rev >= Self.statesOfAReturn {
            leaderAwaySince = nil
        }
        seen = (epoch, rev)
        seenMv = f["manifestVersion"] as? Int ?? 0
        errorText = nil

        var pres: [String: PairPresenceEntry] = [:]
        for (k, v) in (f["presence"] as? [String: Any] ?? [:]) {
            guard let d = v as? [String: Any] else { continue }
            pres[k] = PairPresenceEntry(
                role: PairRole(rawValue: d["role"] as? String ?? "") ?? .follower,
                status: d["status"] as? String ?? "",
                name: d["name"] as? String ?? "",
                ready: d["ready"] as? Bool ?? false,
                trust: d["trust"] as? String,
                features: d["features"] as? [String] ?? [])
        }
        presence = pres

        let snap = PairSnapshot(
            sessionId: f["sessionId"] as? String,
            workEpoch: epoch,
            manifestVersion: seenMv,
            phase: PairPhase(rawValue: f["phase"] as? String ?? "") ?? .waiting,
            spreadId: f["spreadId"] as? String,
            offset: f["offset"] as? Int ?? 0,
            leaderSide: PairSide(rawValue: f["leaderSide"] as? String ?? "") ?? .left)
        if let closed = closedMark {
            let mark = PairBookMark(workEpoch: epoch, offset: snap.offset)
            closedMark = closed.isSameBook(as: mark) ? mark : nil
        }
        let hasNewTable = lastState.map { $0.workEpoch != epoch } ?? false
        lastState = snap

        // Status follows the committed phase.
        if member != nil {
            switch snap.phase {
            case .waiting:
                status = role == .leader ? .waiting : .pending
            default:
                status = .paired
            }
        }
        switch snap.phase {
        case .selecting:
            guard reopening == nil else { break }
            isBrowsing = role == .leader && hasBook
            // Known from the server alone after the app was started again.
            if isBrowsing, closedMark == nil {
                closedMark = PairBookMark(workEpoch: epoch, offset: snap.offset)
            }
        // While the reader stays closed the browsing goes on, whether the
        // server has heard of it or not. Another work ends both.
        case .loading, .reading, .paused: if closedMark == nil { isBrowsing = false }
        case .waiting: isBrowsing = false
        }

        let isBack = !isCurrent
        isCurrent = true
        noteReader()
        if snap.phase == .selecting {
            browsingIsForgotten = false
        } else if isBack || hasNewTable {
            // A shift that comes into force ends it for the server, too.
            browsingIsForgotten = true
        }
        // The server names these phases only while no work is loading.
        if pick?.isLoading == true, [.selecting, .reading, .waiting].contains(snap.phase) {
            pick = nil
        }
        sayBrowsing()
        // The book changed while the line was gone: the page of the old one
        // is not where the pair is.
        if isBack, hasBook, !holdsManifest(of: snap) { projection = nil }
        applyCommitted()
        if isBack { onLive?() }
        watchLeader()
    }

    private func holdsManifest(of s: PairSnapshot) -> Bool {
        manifest != nil && manifestEpoch == s.workEpoch && manifestMV == s.manifestVersion
    }

    /// Applies the last STATE, once the manifest it references is here.
    private func applyCommitted() {
        guard let snap = lastState, !hasBook || holdsManifest(of: snap) else { return }
        let (epoch, rev) = seen
        if applied.epoch == epoch && applied.rev >= rev { return }
        if epoch < applied.epoch { return }
        applied = (epoch, rev)
        applyState(snap)
        if let rid = appliedPending.removeValue(forKey: rev) {
            sendApplied(requestId: rid, rev: rev, epoch: epoch)
        }
        maybeBootstrap(snap)
    }

    /// pairedView.apply — project the committed spread onto this device.
    private func applyState(_ s: PairSnapshot) {
        if s.phase == .selecting || s.phase == .waiting { projection = nil }
        guard let manifest, let sid = s.spreadId,
              let si = manifest.spreadIndex(byId: sid),
              let role else { return }
        let spread = manifest.spreadTable[si]
        sharedFolder = spread.chapterFolder
        guard s.phase == .reading || s.phase == .loading || s.phase == .paused else { return }
        let proj = PairModel.project(spread: spread, role: role,
                                     leaderSide: s.leaderSide)
        projection = PairProjection(
            spreadIndex: si, spreadTotal: manifest.spreadTable.count,
            ref: proj.ref,
            chapterFolder: spread.chapterFolder)
    }

    private func sendApplied(requestId: String, rev: Int, epoch: Int) {
        let req = envelope(type: "APPLIED", payload: ["requestId": requestId],
                           workEpoch: epoch, baseRevision: rev)
        sendReq(req)
    }

    /// Leader bootstrap (pairController._maybeBootstrapWork): a fresh pair
    /// with no manifest shares the leader's current/last-read work.
    private func maybeBootstrap(_ s: PairSnapshot) {
        guard !bootstrapTried, role == .leader, s.phase == .selecting,
              s.manifestVersion == 0 else { return }
        bootstrapTried = true
        Task { [weak self] in
            guard let self, let pick = await self.bootstrapWork?() else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                _ = self.openWork(folder: pick.folder, page: pick.page)
            }
        }
    }

    private func onManifest(_ f: [String: Any]) {
        guard (f["kind"] as? String) == "manifest-chunk",
              let idx = f["index"] as? Int, let count = f["count"] as? Int,
              count >= 1, idx >= 0, idx < count,
              let data = f["data"] as? String,
              let digest = f["digest"] as? String else {
            errorText = "manifest_error"; return
        }
        let epoch = f["workEpoch"] as? Int ?? -1
        let mv = f["manifestVersion"] as? Int ?? -1
        // Re-delivery of the held manifest → re-READY (post-RESUME).
        if manifest != nil && manifestEpoch == epoch && manifestMV == mv {
            sendReady(); return
        }
        // Stale delivery — ignore entirely.
        if let haveE = manifestEpoch, let haveM = manifestMV,
           (epoch < haveE || (epoch == haveE && mv < haveM)) { return }
        let key = "\(f["sessionId"] as? String ?? "")|\(epoch)|\(mv)"
        if chunks?.key != key {
            chunks = (key: key, digest: digest, count: count,
                      parts: [String?](repeating: nil, count: count), got: 0,
                      epoch: epoch, mv: mv)
        }
        guard var b = chunks else { return }
        if b.digest != digest || b.count != count {
            chunks = nil; errorText = "manifest_error"; return
        }
        if b.parts[idx] == nil {
            b.parts[idx] = data; b.got += 1
            chunks = b
        }
        if b.got == b.count { finishManifest(b) }
    }

    private func finishManifest(_ b: (key: String, digest: String, count: Int,
                                      parts: [String?], got: Int,
                                      epoch: Int, mv: Int)) {
        chunks = nil
        let text = b.parts.compactMap { $0 }.joined()
        guard text.utf8.count <= 32 * 1024 * 1024,
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["digest"] as? String) == b.digest,
              CanonicalJSON.manifestDigest(obj) == b.digest,
              let parsed = PairManifest.parse(obj) else {
            errorText = "manifest_error"; return
        }
        manifest = parsed
        manifestEpoch = b.epoch
        manifestMV = b.mv
        sendReady()
        applyCommitted()
    }

    /// READY once per (workEpoch, manifestVersion) — rides the manifest's
    /// own epoch (the commit STATE may lag the chunks).
    private func sendReady() {
        guard member != nil, let e = manifestEpoch, let mv = manifestMV else { return }
        let key = "\(e):\(mv)"
        if readyFor == key { return }
        readyFor = key
        Task {
            _ = try? await sendRequest("READY", payload: ["manifestVersion": mv],
                                       workEpoch: e)
        }
    }

    // MARK: - Session control

    func approve() async throws {
        guard let jr = joinRequest else { return }
        joinRequest = nil
        try await sendRequest("APPROVE", payload: ["memberId": jr.memberId])
    }

    func rejectJoin() async throws {
        guard let jr = joinRequest else { return }
        joinRequest = nil
        try await sendRequest("REJECT", payload: ["memberId": jr.memberId])
    }

    /// Leader-only member-scoped removal. The server rotates the
    /// invitation/member/relay epochs and answers with INVITE + STATE;
    /// this method intentionally performs no local pre-mutation.
    func kick(memberId: String) async throws {
        guard !memberId.isEmpty else { throw PairError.malformed("memberId required") }
        try await sendRequest("KICK", payload: ["memberId": memberId])
    }

    /// Polite leave — the server ENDs the session for both sides.
    /// Faithful port of web `_leaveBound`: the transport is detached so that
    /// nothing closes it before LEAVE is out; close runs right behind it.
    /// An entry still awaiting its ACK is left once it is bound — a LEAVE
    /// sent earlier is rejected NO_SESSION and the peer sits in peer-away
    /// until the resume window ends. Without a line the seat is given back
    /// on a line of its own (`PairFarewell`).
    func leave() {
        if entryAwaitingAck {
            leavesOnceBound = true
            return
        }
        giveSeatBack()
        finishEnded(reason: "left", byUser: true)
    }

    private func giveSeatBack() {
        if bound, let t = transport {
            let bye = envelope(type: "LEAVE", payload: [:])
            transport = nil
            Task { [before = lastSend] in
                await before?.value
                // Web sends LEAVE then closes — the socket's close handshake
                // flushes the queued frame (no post-send wait).
                try? await t.send(bye.text)
                await t.closeSocket()
            }
        } else if let seat = member ?? credStore, let url = urlProvider() {
            let farewell = PairFarewell(
                seat: seat, url: url, token: tokenProvider(),
                transportFactory: transportFactory, clock: clock,
                until: (offlineSince ?? seat.lostAt ?? clock.now()) + resumeWindow)
            Task { await farewell.say() }
        }
    }

    /// Entry frame sent but its ACK not yet arrived — the server has not
    /// bound member→link, so LEAVE would be rejected NO_SESSION. A
    /// reconnect in progress is NOT this case: its seat is known.
    private var entryAwaitingAck: Bool {
        status == .connecting && transport != nil && entryCont == nil && member == nil
    }

    /// `taken` is called once the server has answered.
    func setActivity(_ state: String, taken: (() -> Void)? = nil) {
        guard ["active", "suspended", "selecting"].contains(state) else { return }
        suspended = (state == "suspended")
        Task {
            guard (try? await sendRequest("SET_ACTIVITY", payload: ["state": state])) != nil
            else { return }
            taken?()
        }
    }

    /// To the server, a leader who was away is not looking for a work any
    /// more. Told again once it is known what happened meanwhile, and not
    /// while a work may be opening: after that, this would take both out of
    /// it again.
    private func sayBrowsing() {
        guard browsingIsForgotten, isBrowsing, pick == nil, bound, !suspended else { return }
        browsingIsForgotten = false
        setActivity("selecting")
    }

    private func pickFailed() {
        pick = nil
        sayBrowsing()
    }

    /// scenePhase wiring, of the app and not of a window: suspended while
    /// backgrounded (web pagehide).
    /// `.inactive` alone (notification centre, app switcher) is not leaving.
    /// The local flag tracks the phase even while unbound — during a
    /// reconnect `bound` is false and skipping the update left the flag
    /// stale, so the RESUME bind re-asserted "suspended" for an app that
    /// was already foregrounded, wedging the session paused (#216).
    func scenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            guard !inBackground else { return }
            inBackground = true
            suspended = true
            retryTask?.cancel(); retryTask = nil
            // The app may be ended without another word.
            saveSeat()
            if bound { setActivity("suspended") }
        case .active:
            guard inBackground else { return }
            inBackground = false
            suspended = false
            comeBack()
            if bootResumeWaits { bootResume() }
        default:
            break
        }
    }

    /// The app is on screen again. The process may have been stopped, with
    /// nothing noticed since: a line that has been quiet for too long broke
    /// when it last spoke.
    private func comeBack() {
        guard member != nil else { return }
        if bound, isQuiet { lineLost(at: lastRx) }
        guard !bound else {
            saveSeat()
            // What the server said while the process was stopped is heard
            // only now, and before this answer.
            setActivity("active") { [weak self, isBrowsing] in
                guard let self, isBrowsing else { return }
                self.browsingIsForgotten = true
                self.sayBrowsing()
            }
            watchLeader()
            return
        }
        if let offlineSince, isOver(offlineSince) {
            finishEnded(reason: "resume_expired")
            return
        }
        armWindow()
        retryCount = 0
        takeLineUp()
    }

    /// The user closed the shared reader. For the leader, closing it while
    /// both read means looking for another work (web sidebar-open); in the
    /// other phases, and for the follower, it is a look at the shelf.
    func closeReader() {
        closedMark = lastState.map { PairBookMark(workEpoch: $0.workEpoch, offset: $0.offset) }
        noteReader()
        guard role == .leader, PairReaderGate.closeSignalsSelecting(phase) else { return }
        isBrowsing = true
        browsingIsForgotten = false
        // Off the line it is said after RESUME.
        if bound { setActivity("selecting") }
    }

    /// The user goes back to the shared reader.
    func reopenReader() {
        closedMark = nil
        noteReader()
        guard isBrowsing, bound else { return }
        isBrowsing = false
        let this = UUID()
        reopening = this
        setActivity("active") { [weak self] in
            if self?.reopening == this { self?.reopening = nil }
        }
    }

    // MARK: - Reader intents (sendIntent port — gated on canMove)

    @discardableResult
    func turn(delta: Int, crossChapter: Bool, fromChapter: String?) -> Bool {
        guard canMove, delta == 1 || delta == -1 else { return false }
        send(type: "TURN", payload: [
            "delta": delta, "crossChapter": crossChapter,
            "fromChapter": fromChapter ?? NSNull(),
            "manifestVersion": seenMv])
        return true
    }

    @discardableResult
    func goto(page: PairPageRef) -> Bool {
        guard canMove else { return false }
        send(type: "GOTO", payload: [
            "page": ["folder": page.folder, "name": page.name],
            "manifestVersion": seenMv])
        return true
    }

    @discardableResult
    func setOffset(_ offset: Int) -> Bool {
        guard canMove, offset == 0 || offset == 1 else { return false }
        send(type: "SET_OFFSET", payload: ["offset": offset,
                                           "manifestVersion": seenMv])
        return true
    }

    @discardableResult
    func swapSides() -> Bool {
        guard canMove, let cur = lastState?.leaderSide else { return false }
        send(type: "SWAP_SIDES",
             payload: ["leaderSide": cur == .right ? "left" : "right",
                       "manifestVersion": seenMv])
        return true
    }

    /// Leader-only work pick. `page` resolves the initial position; a
    /// hidden-root veto mirrors the web's `_visBlocksFolder` gate.
    @discardableResult
    func openWork(folder: String, page: PairPageRef?, offset: Int? = nil) -> Bool {
        guard role == .leader, paired else { return false }
        if visibilityBlocks?(folder) == true { return false }
        guard let page else { return false }
        var p: [String: Any] = [
            "folder": folder,
            "page": ["folder": page.folder, "name": page.name],
            "manifestVersion": seenMv]
        if let offset { p["offset"] = offset }
        let req = envelope(type: "OPEN_WORK", payload: p)
        pick = (req.requestId, isLoading: false)
        sendReq(req)
        return true
    }

    /// Fire-and-forget data send (web _dataSend on server-ws == _ctlSend).
    private func send(type: String, payload: [String: Any]) {
        sendReq(envelope(type: type, payload: payload))
    }

    /// Send a framed request without tracking its ACK (fire-and-forget).
    private func sendReq(_ req: OutRequest) {
        enqueue(req.text)
    }

    /// Encode + send an ad-hoc frame (PONG) outside the request pipeline.
    private func sendRaw(_ frame: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: frame) else { return }
        enqueue(String(decoding: d, as: UTF8.self))
    }

    /// Leader picking a work through the shared resolver (openWork intent).
    /// `fromStart` (「最初から読む」) opens the pair at the first page, not
    /// at the saved one — it was dropped, so the button's name and the
    /// page the pair opened on disagreed. Of two picks the later one counts,
    /// whichever finds its page first.
    func pickWork(folder: String, fromStart: Bool = false) async -> Bool {
        guard role == .leader, paired else { return false }
        if visibilityBlocks?(folder) == true { return false }
        pickSeq += 1
        let seq = pickSeq
        guard let page = await openWorkResolver?(folder, fromStart), seq == pickSeq
        else { return false }
        return openWork(folder: folder, page: page)
    }

    // MARK: - Teardown

    private func finishEnded(reason: String, byUser: Bool = false) {
        let wasLive = lastState != nil
        if member != nil || byUser { credStore = nil }
        hangUp()
        clearPair()
        status = .ended(reason: reason)
        endReason = reason
        if byUser { onLeft?() } else { onEnded?(reason, wasLive) }
    }

    /// Stop the session locally without sending LEAVE (connection gone).
    func disconnect() {
        let key = savedMemberKey
        setAside()
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// The line only: the seat stays saved, for when the same reader signs
    /// in again within the resume window.
    func setAside() {
        if offlineSince == nil { offlineSince = clock.now() }
        saveSeat()
        hangUp()
        clearPair()
        status = .idle
        onLeft?()
    }
}

extension Int {
    var radix36: String { String(self, radix: 36) }
}
