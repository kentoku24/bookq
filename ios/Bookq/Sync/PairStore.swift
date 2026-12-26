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
    /// Whether the paired reader is the presented screen on this device.
    /// The blackout rule (C1) belongs to the follower only while that
    /// screen is up; the shelf and the solo reader stay lit (C4).
    @Published var pairedReaderOpen = false

    struct Member: Codable, Equatable {
        var sessionId: String
        var memberId: String
        var role: String        // "leader" | "follower"
        var resumeToken: String
        var trust: String?      // member | guest — immutable after admission
    }

    var paired: Bool {
        guard member != nil, let s = lastState else { return false }
        return s.phase != .waiting
    }
    var role: PairRole? { member.flatMap { PairRole(rawValue: $0.role) } }
    var phase: PairPhase? { lastState?.phase }
    var bound: Bool { member != nil && status != .idle && status != .connecting }
    var isReconnecting: Bool { member != nil && status == .connecting }

    /// The follower's screen goes black when the line is gone or the leader
    /// is not active. A hidden / unreadable shared book still yields to
    /// this while the link is broken (C23/C26 stay behind blackout).
    var isBlackedOut: Bool {
        guard role == .follower, pairedReaderOpen, let m = member else { return false }
        if transport == nil || status == .connecting { return true }
        let leader = presence.first { $0.key != m.memberId }?.value
        return leader?.status != "active"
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
    private let clock: PairClock
    private let random: () -> Double
    /// Leader bootstrap / openWork initial-page resolution: the folder,
    /// and whether to start at its first page instead of the saved one.
    var openWorkResolver: ((String, Bool) async -> PairPageRef?)?
    /// Folder a hidden-root check must veto before it reaches the wire.
    var visibilityBlocks: ((String) -> Bool)?
    /// Async visibility check for a leader's pick (C21, C22): unknown is
    /// fetched before deciding, and a failed fetch refuses the pick.
    var visibilityGate: ((String) async -> Bool)?
    /// Whether the shared book currently blocks movement intents (C24, C26).
    var currentWorkBlocked: (() -> Bool)?
    /// Leader bootstrap: which work to share when paired with no manifest.
    var bootstrapWork: (() async -> (folder: String, page: PairPageRef)?)?
    /// The leader's queued pick waited past five seconds without a line (C13).
    var onPendingPickExpired: (() -> Void)?

    private var transport: PairTransporting?
    private var eventTask: Task<Void, Never>?
    private var linkGen = 0
    private var pending: [String: CheckedContinuation<Void, Error>] = [:]
    private var ridSeq = 0
    private var sendChain: Task<Void, Never>?

    // protocol mirrors (pairClient.js _seen/_applied/_readyFor/_deferredState)
    private var seen = (epoch: -1, rev: -1)
    private var applied = (epoch: -1, rev: -1)
    private var seenMv = 0
    private var readyFor: String?
    private var deferredState: [String: Any]?
    private var manifestMV: Int?
    private var manifestEpoch: Int?
    private var chunks: (key: String, digest: String, count: Int,
                         parts: [String?], got: Int,
                         epoch: Int, mv: Int)?
    private var appliedPending: [Int: String] = [:]   // revision -> requestId

    // reconnect machine
    private var offlineSince: Date?
    private var retryCount = 0
    private var retryTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var livenessTask: Task<Void, Never>?
    private var lastRx = Date.distantPast
    private var attemptingResume = false
    private var entryType: String?
    private var entryPayload: [String: Any] = [:]
    private let resumeWindow: TimeInterval
    private var bootstrapTried = false
    private var suspended = false
    private var isAway = false
    private var isBrowsing = false
    private var pendingPick: (folder: String, page: PairPageRef, at: Date)?
    private var pendingPickTask: Task<Void, Never>?
    private var resignTask: Task<Void, Never>?
    private var savedCredentialKey: String?
    private var entryToken = 0
    /// Ownership fence for a pair/entry generation. A detached LEAVE may
    /// finish its socket work after accountChanged() or a replacement entry;
    /// only a task whose captured generation is still current may mutate
    /// the store afterwards.
    private var pairStateGeneration = 0
    /// Entry ACK/REJECT frames watched for a detached in-flight-entry LEAVE.
    /// They are observed even after the link generation is invalidated, but
    /// never rebind a newer store generation.
    private var detachedEntryWatches: Set<String> = []
    private var detachedEntryResults: [String: [String: Any]] = [:]

    private var credStore: Member? {
        readCredStore()
    }

    private func readCredStore() -> Member? {
        let key = persistKey()
        guard let data = UserDefaults.standard.data(forKey: key),
              let m = try? JSONDecoder().decode(Member.self, from: data)
        else { return nil }
        savedCredentialKey = key
        return m
    }

    private func storeCred(_ m: Member) {
        let key = persistKey()
        if let d = try? JSONEncoder().encode(m) {
            UserDefaults.standard.set(d, forKey: key)
            savedCredentialKey = key
        }
    }

    private func clearSavedCreds() {
        var keys = Set<String>()
        keys.insert(persistKey())
        if let savedCredentialKey { keys.insert(savedCredentialKey) }
        for k in keys { UserDefaults.standard.removeObject(forKey: k) }
        savedCredentialKey = nil
    }

    private let persistKey: () -> String

    init(url: @escaping () -> URL?, token: @escaping () -> String?,
         transportFactory: @escaping () -> PairTransporting = { PairSocket() },
         persistKey: @escaping () -> String = { "bookq.pairSync.v1" },
         resumeWindow: TimeInterval = 300,
         clock: PairClock? = nil,
         random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.urlProvider = url
        self.tokenProvider = token
        self.transportFactory = transportFactory
        self.persistKey = persistKey
        self.resumeWindow = resumeWindow
        self.clock = clock ?? SystemPairClock()
        self.random = random
    }

    // MARK: - Entry ops

    /// Silent boot resume (web boot()): adopt persisted creds if any.
    func bootResume() {
        guard status == .idle, credStore != nil else { return }
        Task { _ = try? await resume() }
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
        guard let creds = member ?? readCredStore() else {
            finishEnded(reason: "credentials_lost"); return
        }
        if offlineSince == nil { offlineSince = clock.now() }
        try await entry(.resume, type: "RESUME",
                            payload: ["memberId": creds.memberId,
                                      "resumeToken": creds.resumeToken],
                            sessionId: creds.sessionId, memberOverride: creds)
    }

    private enum EntryMode { case create, join, match, resume }

    private func entry(_ mode: EntryMode, type: String,
                       payload: [String: Any], sessionId: String?,
                       memberOverride: Member? = nil) async throws {
        entryToken += 1
        let token = entryToken
        if mode == .resume {
            // Reconnecting keeps the pair state, projection and page on
            // screen; only the line is replaced (C5, C9, C15).
            retryTask?.cancel(); retryTask = nil
            closeCurrentLink()
            if offlineSince == nil { offlineSince = clock.now() }
            attemptingResume = true
            if let mo = memberOverride { member = mo }
            entryType = type
            entryPayload = withLifecycleFeature(payload)
            status = .connecting
            openSocket()
            try await withCheckedThrowingContinuation { cont in
                entryCont = cont
                armEntryTimeout(token: token)
            }
            return
        }
        // Leave politely first, then reset (web _leaveBound + _teardownLink).
        if bound { _ = try? await sendRequest("LEAVE", payload: [:]) }
        teardown()
        attemptingResume = false
        if let mo = memberOverride { member = mo }
        entryType = type
        entryPayload = withLifecycleFeature(payload)
        status = .connecting
        openSocket()
        // The entry request is sent from onHello; ACK/REJECT resolves it.
        try await withCheckedThrowingContinuation { cont in
            entryCont = cont
            armEntryTimeout(token: token)
        }
    }

    private var entryCont: CheckedContinuation<Void, Error>?
    private var entryRequestId: String?
    private var relayEpoch: String?
    private var memberEpochSeen = false

    private func withLifecycleFeature(_ payload: [String: Any]) -> [String: Any] {
        var out = payload
        var features = payload["features"] as? [String] ?? []
        if !features.contains("pair-lifecycle-v1") {
            features.append("pair-lifecycle-v1")
        }
        out["features"] = features
        return out
    }

    private func armEntryTimeout(token: Int) {
        let budget: TimeInterval = 10
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(seconds: budget)
            guard !Task.isCancelled, self.entryToken == token,
                  let c = self.entryCont else { return }
            self.entryCont = nil
            self.entryRequestId = nil
            self.connectionLost(at: self.clock.now())
            c.resume(throwing: PairError.disconnected)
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
        // A detached in-flight-entry LEAVE still needs the one entry outcome
        // it is waiting for. Capture that frame before the generation fence;
        // when the link is stale it is used only to address the LEAVE and is
        // never dispatched into the replacement pair state.
        if case .frame(let text) = ev,
           let data = text.data(using: .utf8),
           let f = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let rid = f["requestId"] as? String,
           detachedEntryWatches.contains(rid),
           let type = f["type"] as? String,
           type == "ACK" || type == "REJECT" {
            detachedEntryResults[rid] = f
            if gen != linkGen { return }
        }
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
        case .closed, .failed:
            linkDead()
        }
    }

    private func armLiveness() {
        livenessTask?.cancel()
        livenessTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(seconds: 20)
            guard !Task.isCancelled else { return }
            // 4 missed server PINGs — treat as a black-holed path.
            if self.clock.now().timeIntervalSince(self.lastRx) >= 20 {
                self.linkDead()
            }
        }
    }

    private func linkDead() {
        connectionLost(at: clock.now())
    }

    /// The line is gone (or found silent). Keep the pair state — the
    /// projection, presence and save stay for the resume window (C5, C8).
    private func connectionLost(at when: Date) {
        closeCurrentLink()
        livenessTask?.cancel(); livenessTask = nil
        if member != nil {
            if offlineSince == nil { offlineSince = when }
            status = .connecting
            readyFor = nil
            deferredState = nil
            chunks = nil
            appliedPending.removeAll()
            attemptingResume = false
            armExpiry()
            if !isAway {
                scheduleRetry()
            }
        } else {
            retryTask?.cancel(); retryTask = nil
            deadlineTask?.cancel(); deadlineTask = nil
            status = .idle
        }
    }

    private func closeCurrentLink() {
        linkGen += 1
        eventTask?.cancel(); eventTask = nil
        livenessTask?.cancel(); livenessTask = nil
        sendChain = nil
        let t = transport; transport = nil
        if let t { Task { await t.closeSocket() } }
        let pend = pending; pending.removeAll()
        for (_, c) in pend { c.resume(throwing: PairError.disconnected) }
        if let c = entryCont {
            entryCont = nil
            c.resume(throwing: PairError.disconnected)
        }
        entryRequestId = nil
    }

    private func scheduleRetry() {
        retryTask?.cancel(); retryTask = nil
        guard member != nil, status == .connecting else { return }
        armExpiry()
        guard member != nil, status == .connecting else { return }
        guard !isAway else { return }
        guard let since = offlineSince else {
            offlineSince = clock.now()
            scheduleRetry()
            return
        }
        let now = clock.now()
        let deadline = since.addingTimeInterval(resumeWindow)
        if now >= deadline {
            finishEnded(reason: "resume_expired")
            return
        }
        let base = [0.5, 1.0, 2.0, 5.0][min(retryCount, 3)]
        let jitter = random() * 0.5
        let delay = base + jitter
        retryCount += 1
        // A retry at/after the deadline is not scheduled: the exact
        // deadline ends the pair (C8 — no premature expiry).
        if now.addingTimeInterval(delay) >= deadline { return }
        retryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(seconds: delay)
            guard !Task.isCancelled else { return }
            guard self.member != nil, !self.isAway else { return }
            if let since = self.offlineSince,
               self.clock.now().timeIntervalSince(since) >= self.resumeWindow {
                self.finishEnded(reason: "resume_expired")
                return
            }
            self.retryTask = nil
            self.beginResumeAttempt()
        }
    }

    private func armExpiry() {
        deadlineTask?.cancel(); deadlineTask = nil
        guard let since = offlineSince, member != nil, status == .connecting else { return }
        let remaining = since.addingTimeInterval(resumeWindow).timeIntervalSince(clock.now())
        if remaining <= 0 {
            finishEnded(reason: "resume_expired")
            return
        }
        deadlineTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(seconds: remaining)
            guard !Task.isCancelled else { return }
            guard self.member != nil, self.status == .connecting else { return }
            self.finishEnded(reason: "resume_expired")
        }
    }

    private func beginResumeAttempt() {
        retryTask?.cancel(); retryTask = nil
        guard member != nil else { return }
        if let since = offlineSince,
           clock.now().timeIntervalSince(since) >= resumeWindow {
            finishEnded(reason: "resume_expired")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.resume()
        }
    }

    private func teardown() {
        closeCurrentLink()
        retryTask?.cancel(); retryTask = nil
        deadlineTask?.cancel(); deadlineTask = nil
        resignTask?.cancel(); resignTask = nil
        clearPairState()
        offlineSince = nil; retryCount = 0
        suspended = false
        isAway = false
        attemptingResume = false
        entryType = nil
        entryPayload = [:]
    }

    /// Clears the pair in hand (member, state, manifest, projection) —
    /// not the link or the save. Used by ended/account switch.
    private func clearPairState() {
        pairStateGeneration += 1
        member = nil; code = nil; joinRequest = nil
        guestToken = nil; invite = nil
        memberEpoch = 0; relayEpoch = nil; memberEpochSeen = false
        lastState = nil; manifest = nil; projection = nil
        presence = [:]
        seen = (-1, -1); applied = (-1, -1); seenMv = 0
        readyFor = nil; deferredState = nil
        manifestMV = nil; manifestEpoch = nil; chunks = nil
        appliedPending = [:]
        bootstrapTried = false
        isBrowsing = false
        pendingPick = nil
        pendingPickTask?.cancel(); pendingPickTask = nil
        pairedReaderOpen = false
    }

    // MARK: - Account / lifecycle hooks

    /// Another account signed in or the session ended: the link and the
    /// in-memory pair go, the saved seat for its own key stays (C16).
    /// No LEAVE is sent.
    func accountChanged() {
        retryTask?.cancel(); retryTask = nil
        deadlineTask?.cancel(); deadlineTask = nil
        closeCurrentLink()
        clearPairState()
        offlineSince = nil; retryCount = 0
        attemptingResume = false
        suspended = false
        isAway = false
        entryType = nil; entryPayload = [:]
        status = .idle
        endReason = nil
        savedCredentialKey = nil
    }

    // MARK: - Frame dispatch (inbound)

    private func dispatch(_ f: [String: Any]) {
        guard (f["v"] as? Int) == 1 else {
            finishEnded(reason: "incompatible"); return
        }
        if let m = member, let sid = f["sessionId"] as? String,
           sid != m.sessionId {
            // A late frame from a previous session must not touch this one.
            if (f["type"] as? String) == "END" { return }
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
        entryRequestId = req.requestId
        sendReq(req)
    }

    // MARK: - Requests

    /// requestId + pre-encoded frame text — Sendable so it can cross
    /// into the send Task without dragging `[String: Any]` along.
    private struct OutRequest: Sendable {
        var requestId: String
        var text: String
    }

    private func rid() -> String {
        ridSeq += 1
        return "r\(ridSeq)\(Int.random(in: 0..<2176782336).radix36)"
    }

    private func envelope(type: String, payload: [String: Any],
                          sessionId: String? = nil,
                          workEpoch: Int? = nil, baseRevision: Int? = nil) -> OutRequest {
        let requestId = rid()
        let stampedPayload = withRelayEpoch(type: type, payload: payload)
        let f: [String: Any] = [
            "v": 1, "requestId": requestId,
            "sessionId": sessionId ?? member?.sessionId ?? NSNull(),
            "workEpoch": workEpoch ?? max(seen.epoch, 0),
            "baseRevision": baseRevision ?? max(seen.rev, 0),
            "type": type, "payload": stampedPayload,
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
        guard member != nil, transport != nil, status != .connecting else {
            throw PairError.disconnected
        }
        let req = envelope(type: type, payload: payload,
                           workEpoch: workEpoch, baseRevision: baseRevision)
        try await withCheckedThrowingContinuation { cont in
            pending[req.requestId] = cont
            sendReq(req)
        }
    }

    private func onAck(_ f: [String: Any]) {
        guard let rid = f["requestId"] as? String,
              let cont = pending.removeValue(forKey: rid) else { return }
        let data = f["data"] as? [String: Any] ?? [:]
        let requestType = f["request"] as? String
        let isEntry = (rid == entryRequestId)
        if isEntry { entryRequestId = nil }
        if isEntry || (data["sessionId"] != nil && data["resumeToken"] != nil
                       && member == nil) {
            bindFromAck(data, requestType: requestType,
                        persist: !detachedEntryWatches.contains(rid))
        }
        cont.resume(returning: ())
    }

    private func onReject(_ f: [String: Any]) {
        let reason = f["reason"] as? String ?? "malformed"
        let rid = f["requestId"] as? String
        let cont = rid.flatMap { pending.removeValue(forKey: $0) }
        let isEntry = rid != nil && rid == entryRequestId
        if isEntry { entryRequestId = nil }
        if isEntry && attemptingResume {
            switch reason {
            case "resume_in_use":
                cont?.resume(throwing: PairError.rejected(reason: reason, snapshot: nil))
                status = .connecting
                armExpiry()
                scheduleRetry()
            case "bad_resume":
                cont?.resume(throwing: PairError.rejected(reason: reason, snapshot: nil))
                finishEnded(reason: "session_lost")
            default:
                cont?.resume(throwing: PairError.rejected(reason: reason, snapshot: nil))
                finishEnded(reason: reason)
            }
            return
        }
        // reject + latest snapshot (§3.4): adopt committed state verbatim.
        if let snap = f["snapshot"] as? [String: Any] {
            adoptSnapshot(snap)
        }
        let wasEntry = cont != nil && member == nil && !attemptingResume
        cont?.resume(throwing: PairError.rejected(
            reason: reason, snapshot: f["snapshot"] as? [String: Any]))
        if wasEntry {
            // Dead-end entry (bad code etc.) — don't hold the socket.
            errorText = reason
            teardown()
            status = .idle
        }
    }

    private func bindFromAck(_ d: [String: Any], requestType: String?,
                             persist: Bool = true) {
        guard let sid = d["sessionId"] as? String,
              let mid = d["memberId"] as? String,
              let role = d["role"] as? String,
              let tok = d["resumeToken"] as? String else { return }
        // MATCH ambiguous: no bind fields — caller handles candidates.
        if d["ambiguous"] as? Bool == true { return }
        let m = Member(sessionId: sid, memberId: mid, role: role,
                       resumeToken: tok, trust: d["trust"] as? String)
        member = m
        if persist { storeCred(m) }
        if let c = d["code"] as? String { code = c }
        if let gt = d["guestToken"] as? String { guestToken = gt }
        if let inv = d["invite"] as? [String: Any],
           let parsed = parseInvitation(inv) {
            adoptInvite(parsed)
        }
        let isResume = (requestType == "RESUME") || attemptingResume
        retryTask?.cancel(); retryTask = nil
        deadlineTask?.cancel(); deadlineTask = nil
        readyFor = nil
        retryCount = 0; offlineSince = nil; attemptingResume = false
        // JOIN binds a *pending* candidate — paired only once the leader's
        // APPROVE lands and STATE shows both members active.
        if requestType == "JOIN" {
            status = .pending
        } else if isResume, lastState?.phase == .waiting {
            status = role == PairRole.leader.rawValue ? .waiting : .pending
        } else {
            status = .paired
        }
        if isResume {
            // The server re-marks a resumed member 'active' — a locally
            // asserted suspension must be re-sent or the session un-pauses
            // for a member nobody can see. RESUME itself does not close the
            // server's browse flag, so `selecting` is deliberately not
            // re-asserted here (web pairClient parity): a stale one can
            // reopen browse after the work commit that already closed it.
            if suspended {
                sendActivityFrame("suspended")
            }
            flushPendingPick()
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
        // A work generation moves only when the server's asynchronous load
        // commits. That commit is the authoritative end of shared browse;
        // a failed load keeps the old generation and therefore keeps the
        // leader's selecting state alive.
        let previousEpoch = seen.epoch
        let previousMv = seenMv
        let stateMv = f["manifestVersion"] as? Int ?? 0
        if epoch > previousEpoch ||
            (epoch == previousEpoch && stateMv > previousMv) {
            isBrowsing = false
        }
        seen = (epoch, rev)
        seenMv = stateMv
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

        // Apply only when we hold the manifest this STATE references.
        let needMv = snap.manifestVersion
        let haveManifest = manifest != nil &&
            manifestEpoch == epoch && manifestMV == needMv
        if needMv > 0 && !haveManifest {
            deferredState = f
            return
        }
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
        guard s.phase == .reading || s.phase == .loading || s.phase == .paused,
              let manifest, let sid = s.spreadId,
              let si = manifest.spreadIndex(byId: sid),
              let role else {
            if s.phase == .waiting { projection = nil }
            // `selecting` keeps the last projection: the leader's return
            // to the same book and its hidden check need it (C29).
            return
        }
        let spread = manifest.spreadTable[si]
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
            guard self.role == .leader, self.paired, !self.isReconnecting else { return }
            _ = self.openWork(folder: pick.folder, page: pick.page)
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
        // Manifest chunks are broadcast just before the commit STATE.
        // Closing browse here shortens the window in which a foregrounding
        // leader would otherwise re-send a stale `selecting`; re-delivery
        // after RESUME is not newer than `seen` and does not clear it.
        if b.epoch > seen.epoch ||
            (b.epoch == seen.epoch && b.mv > seenMv) {
            isBrowsing = false
        }
        sendReady()
        if let d = deferredState {
            deferredState = nil
            onState(d)
        }
    }

    /// READY once per (workEpoch, manifestVersion) — rides the manifest's
    /// own epoch (the commit STATE may lag the chunks).
    private func sendReady() {
        guard member != nil, transport != nil, let e = manifestEpoch,
              let mv = manifestMV else { return }
        let key = "\(e):\(mv)"
        if readyFor == key { return }
        readyFor = key
        sendReq(envelope(type: "READY", payload: ["manifestVersion": mv],
                         workEpoch: e))
    }

    // MARK: - Pending leader pick (C12, C13)

    private func queuePendingPick(folder: String, page: PairPageRef) {
        let now = clock.now()
        pendingPick = (folder: folder, page: page, at: now)
        pendingPickTask?.cancel()
        pendingPickTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(seconds: 5)
            guard !Task.isCancelled else { return }
            guard let p = self.pendingPick,
                  self.clock.now().timeIntervalSince(p.at) >= 5 else { return }
            self.pendingPick = nil
            self.pendingPickTask = nil
            self.onPendingPickExpired?()
        }
    }

    private func flushPendingPick() {
        guard let p = pendingPick else { return }
        pendingPickTask?.cancel(); pendingPickTask = nil
        pendingPick = nil
        guard role == .leader, !isReconnecting, transport != nil,
              clock.now().timeIntervalSince(p.at) < 5 else { return }
        _ = openWork(folder: p.folder, page: p.page)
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
    ///
    /// Connected: detach the transport, end local state synchronously,
    /// then send LEAVE and close only that already-detached socket.
    /// Reconnecting (C19): the local pair ends at once; a separate line
    /// RESUMEs with the seat and sends LEAVE until the resume window ends
    /// (C20). Signed-out/server-switched by AppModel before credentials
    /// disappear (C17).
    func leave() {
        let savedMember = member ?? readCredStore()
        let savedURL = urlProvider()
        let savedToken = tokenProvider()
        let disconnectedAt = offlineSince
        let hadMember = member != nil
        let wasReconnecting = hadMember && status == .connecting
        let currentTransport = transport
        clearSavedCreds()
        if savedMember == nil && !hadMember && currentTransport == nil {
            return
        }
        if hadMember && wasReconnecting {
            let since = disconnectedAt ?? clock.now()
            finishEnded(reason: "left")
            if let savedMember {
                startResign(savedMember, url: savedURL, token: savedToken,
                            deadline: since.addingTimeInterval(resumeWindow))
            }
            return
        }
        if let t = currentTransport {
            if member == nil {
                // An entry request may already be on the wire while its ACK
                // is still outstanding. Detach the whole link but keep its
                // reader alive long enough to learn the session id, so the
                // LEAVE is correctly addressed; no ACK rebinds this store.
                let requestId = entryRequestId
                let ownerGeneration = pairStateGeneration
                let watchTask = eventTask
                eventTask = nil
                livenessTask?.cancel(); livenessTask = nil
                retryTask?.cancel(); retryTask = nil
                deadlineTask?.cancel(); deadlineTask = nil
                transport = nil
                if let requestId { detachedEntryWatches.insert(requestId) }
                Task { @MainActor [weak self] in
                    guard let self else {
                        watchTask?.cancel()
                        await t.closeSocket()
                        return
                    }
                    var outcome: [String: Any]?
                    if let requestId {
                        let deadline = self.clock.now().addingTimeInterval(3)
                        while outcome == nil && self.clock.now() < deadline {
                            outcome = self.detachedEntryResults[requestId]
                            if outcome == nil {
                                try? await self.clock.sleep(seconds: 0.05)
                            }
                        }
                        self.detachedEntryWatches.remove(requestId)
                        self.detachedEntryResults.removeValue(forKey: requestId)
                    }
                    watchTask?.cancel()

                    var leaveText: String?
                    if outcome?["type"] as? String == "ACK",
                       let data = outcome?["data"] as? [String: Any],
                       let sessionId = data["sessionId"] as? String {
                        leaveText = self.resignFrame(
                            type: "LEAVE", payload: [:],
                            sessionId: sessionId, id: self.rid())
                    }
                    if let leaveText { try? await t.send(leaveText) }
                    await t.closeSocket()
                    // The socket ritual above is independent, but local state
                    // is not: accountChanged()/a replacement entry advances
                    // the generation, and then this old task must not finish
                    // (or clear) the pair currently in hand.
                    guard self.pairStateGeneration == ownerGeneration else { return }
                    self.finishEnded(reason: "left")
                }
                return
            }
            // Connected leave — detach the transport so teardown cannot
            // close it first; old stream events are cancelled. Local state
            // and the save end synchronously: the task below owns only the
            // already-detached socket and never touches the store again.
            eventTask?.cancel(); eventTask = nil
            livenessTask?.cancel(); livenessTask = nil
            retryTask?.cancel(); retryTask = nil
            deadlineTask?.cancel(); deadlineTask = nil
            linkGen += 1
            transport = nil
            let req = envelope(type: "LEAVE", payload: [:])
            let priorSend = sendChain
            finishEnded(reason: "left")
            Task {
                await priorSend?.value
                try? await t.send(req.text)
                await t.closeSocket()
            }
            return
        }
        finishEnded(reason: "left")
        _ = savedMember
    }

    // MARK: - Leaving a broken line (C19, C20)

    private func startResign(_ m: Member, url: URL?, token: String?,
                             deadline: Date) {
        resignTask?.cancel()
        resignTask = Task { @MainActor [weak self] in
            guard let self, let url else { return }
            var pause: TimeInterval = 1.0
            while !Task.isCancelled, self.clock.now() < deadline {
                if await self.resignAttempt(m, url: url, token: token,
                                            deadline: deadline) {
                    return
                }
                let remaining = deadline.timeIntervalSince(self.clock.now())
                if remaining <= 0 { break }
                try? await self.clock.sleep(seconds: min(pause, remaining))
                if Task.isCancelled { return }
                pause = min(pause * 2, 5)
            }
        }
    }

    /// One separate connection: RESUME with the captured seat, LEAVE after
    /// its ACK, then wait briefly for the END which proves the server
    /// processed the leave. A transport send error is a failed attempt, not
    /// a delivered LEAVE, so the caller retries it inside the resume window.
    private func resignAttempt(_ m: Member, url: URL, token: String?,
                               deadline: Date) async -> Bool {
        let t = transportFactory()
        let stream = await t.connect(url: url, token: token)
        let closer = Task { @MainActor [clock] in
            // END confirmation is quick on a healthy link. Cap one attempt
            // far below the 300s window so a black-holed post-LEAVE link
            // still leaves time for several fresh attempts.
            let remaining = min(
                max(deadline.timeIntervalSince(clock.now()), 0), 10)
            if remaining > 0 { try? await clock.sleep(seconds: remaining) }
            await t.closeSocket()
        }
        defer {
            closer.cancel()
            Task { await t.closeSocket() }
        }
        var resumeId: String?
        var leaveId: String?
        for await ev in stream {
            if clock.now() >= deadline { return false }
            switch ev {
            case .open:
                break
            case .failed, .closed:
                return false
            case .frame(let text):
                guard let data = text.data(using: .utf8),
                      let f = try? JSONSerialization.jsonObject(with: data)
                              as? [String: Any],
                      let type = f["type"] as? String else { continue }
                switch type {
                case "HELLO":
                    let id = rid()
                    resumeId = id
                    let payload: [String: Any] = [
                        "memberId": m.memberId,
                        "resumeToken": m.resumeToken,
                        "features": ["pair-lifecycle-v1"],
                    ]
                    let text = resignFrame(type: "RESUME", payload: payload,
                                           sessionId: m.sessionId, id: id)
                    do {
                        try await t.send(text)
                    } catch {
                        return false
                    }
                case "ACK":
                    let ackId = f["requestId"] as? String
                    if let resumeId, ackId == resumeId {
                        let id = rid()
                        leaveId = id
                        let text = resignFrame(type: "LEAVE", payload: [:],
                                               sessionId: m.sessionId, id: id)
                        do {
                            try await t.send(text)
                        } catch {
                            // The peer only learns the leave when the server
                            // processes this frame. Never mistake a failed
                            // write for delivery; let the retry loop dial a
                            // fresh resignation connection.
                            return false
                        }
                    } else if let leaveId, ackId == leaveId {
                        // Forward-compatible with a server that acknowledges
                        // LEAVE explicitly; END below is the lifecycle-v1
                        // confirmation current servers send instead.
                        return true
                    }
                case "REJECT":
                    let rejectId = f["requestId"] as? String
                    let reason = f["reason"] as? String ?? ""
                    if let resumeId, rejectId == resumeId {
                        // `resume_in_use` means the server still sees another
                        // live link for the seat; back off and try again when
                        // it may have expired. Other RESUME rejections are
                        // terminal (the seat is gone or cannot be resumed).
                        return reason != "resume_in_use"
                    }
                    if let leaveId, rejectId == leaveId {
                        // NO_SESSION is proof the membership is already gone;
                        // other LEAVE rejections do not prove delivery.
                        return reason == "no_session"
                    }
                    if leaveId == nil {
                        // Compatibility with older/terse rejection frames.
                        return reason != "resume_in_use"
                    }
                case "END":
                    if f["sessionId"] as? String == m.sessionId {
                        // Session-scoped or member-scoped END: either way the
                        // captured seat no longer exists. This is also the
                        // normal success confirmation after LEAVE.
                        return true
                    }
                default:
                    break
                }
            }
        }
        return false
    }

    private func resignFrame(type: String, payload: [String: Any],
                             sessionId: String, id: String) -> String {
        let f: [String: Any] = [
            "v": 1, "requestId": id, "sessionId": sessionId,
            "workEpoch": 0, "baseRevision": 0,
            "type": type, "payload": payload,
        ]
        let d = (try? JSONSerialization.data(withJSONObject: f)) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    func setActivity(_ state: String) {
        guard ["active", "suspended", "selecting"].contains(state) else { return }
        suspended = (state == "suspended")
        if state == "selecting" { isBrowsing = true }
        if state == "active" { isBrowsing = false }
        sendActivityFrame(state)
    }

    private func sendActivityFrame(_ state: String) {
        guard member != nil, transport != nil else { return }
        sendReq(envelope(type: "SET_ACTIVITY", payload: ["state": state]))
    }

    /// scenePhase wiring: suspended only in the background (C6), never on
    /// `.inactive`; foreground starts a RESUME at once unless the resume
    /// window has run out (C7, C8).
    func scenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            guard !isAway else { return }
            isAway = true
            suspended = true
            retryTask?.cancel(); retryTask = nil
            if member != nil, transport != nil, status != .connecting {
                sendActivityFrame("suspended")
            }
            if member != nil, status == .connecting { armExpiry() }
        case .active:
            guard isAway else { return }
            isAway = false
            suspended = false
            guard member != nil else { return }
            // The device slept through the link's death: treat it as
            // disconnected at the last frame heard, and count 300s from
            // there (C7/C8).
            if status != .connecting, transport != nil,
               clock.now().timeIntervalSince(lastRx) >= 20 {
                connectionLost(at: lastRx)
            }
            if status == .connecting {
                if let since = offlineSince,
                   clock.now().timeIntervalSince(since) >= resumeWindow {
                    finishEnded(reason: "resume_expired")
                    return
                }
                armExpiry()
                beginResumeAttempt()
            } else if transport != nil {
                let selecting = role == .leader &&
                    (isBrowsing || self.phase == .selecting)
                sendActivityFrame("active")
                if selecting {
                    isBrowsing = true
                    sendActivityFrame("selecting")
                }
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Reader intents (sendIntent port — gated on phase==reading)

    private var readingGated: Bool { lastState?.phase == .reading }

    private var canMove: Bool {
        guard readingGated, member != nil, transport != nil, !isReconnecting,
              !isBlackedOut else { return false }
        if currentWorkBlocked?() == true { return false }
        return true
    }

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
        guard role == .leader, paired, !isReconnecting, transport != nil else {
            return false
        }
        if visibilityBlocks?(folder) == true { return false }
        guard let page else { return false }
        var p: [String: Any] = [
            "folder": folder,
            "page": ["folder": page.folder, "name": page.name],
            "manifestVersion": seenMv]
        if let offset { p["offset"] = offset }
        send(type: "OPEN_WORK", payload: p)
        return true
    }

    /// Fire-and-forget data send (web _dataSend on server-ws == _ctlSend).
    private func send(type: String, payload: [String: Any]) {
        sendReq(envelope(type: type, payload: payload))
    }

    /// Send a framed request without tracking its ACK (fire-and-forget).
    private func sendReq(_ req: OutRequest) {
        let t = transport
        let prev = sendChain
        sendChain = Task { @MainActor in
            await prev?.value
            try? await t?.send(req.text)
        }
    }

    /// Encode + send an ad-hoc frame (PONG) outside the request pipeline.
    private func sendRaw(_ frame: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: frame) else { return }
        let text = String(decoding: d, as: UTF8.self)
        let t = transport
        Task { try? await t?.send(text) }
    }

    /// Leader picking a work through the shared resolver (openWork intent).
    /// While the line is coming back the last pick waits up to five seconds
    /// (C12, C13); an unknown visibility is fetched first (C22).
    func pickWork(folder: String, fromStart: Bool = false) async -> Bool {
        guard role == .leader, paired else { return false }
        if visibilityBlocks?(folder) == true { return false }
        if let visibilityGate, await visibilityGate(folder) { return false }
        guard let page = await openWorkResolver?(folder, fromStart) else { return false }
        if isReconnecting {
            queuePendingPick(folder: folder, page: page)
            return true
        }
        return openWork(folder: folder, page: page)
    }

    // MARK: - Teardown

    private func finishEnded(reason: String) {
        let hadSave = member != nil || savedCredentialKey != nil
        retryTask?.cancel(); retryTask = nil
        deadlineTask?.cancel(); deadlineTask = nil
        closeCurrentLink()
        clearPairState()
        offlineSince = nil; retryCount = 0
        suspended = false
        isAway = false
        attemptingResume = false
        entryType = nil; entryPayload = [:]
        status = .ended(reason: reason)
        endReason = reason
        if hadSave { clearSavedCreds() }
    }

    /// Stop the session locally without sending LEAVE (connection gone).
    func disconnect() {
        clearSavedCreds()
        teardown()
        status = .idle
    }
}

extension Int {
    var radix36: String { String(self, radix: 36) }
}
