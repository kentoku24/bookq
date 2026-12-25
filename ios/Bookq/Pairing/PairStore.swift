import BookqCore
import Combine
import Foundation

enum PairError: Error, Equatable {
    /// The server's word for it.
    case refused(String)
    case disconnected
}

/// Two devices that show one book, each its own side of the spread. The server
/// says where they are; this follows, and passes on what the reader wants.
///
/// A line that breaks is taken up again for five minutes. Nothing that was
/// asked for on the old one is asked for again.
@MainActor
final class PairStore: ObservableObject {
    enum Status: Equatable {
        case idle
        /// For the first time, or again after the line broke.
        case connecting
        /// The leader has a code to give away.
        case waiting
        /// The follower has asked to be let in.
        case pending
        case paired
        case ended(String)
    }

    struct Member: Codable, Equatable {
        var sessionId: String
        var memberId: String
        var role: PairRole
        var resumeToken: String

        fileprivate var credentials: [String: Any] { ["memberId": memberId, "resumeToken": resumeToken] }
    }

    /// Someone who waits to be found, when there are several.
    struct Candidate: Equatable, Identifiable {
        var id: String
        var name: String
        /// Seconds since then.
        var age: Int
    }

    @Published private(set) var status = Status.idle
    @Published private(set) var member: Member?
    @Published private(set) var candidates: [Candidate] = []
    /// The way in for the other device, while there is one.
    @Published private(set) var code: String?
    @Published private(set) var guestToken: String?
    @Published private(set) var state: PairSnapshot?
    @Published private(set) var manifest: PairManifest?
    /// This device's page.
    @Published private(set) var projection: PairProjection?
    /// What went wrong last, until something else is tried.
    @Published private(set) var trouble: String?

    /// Something above is different now.
    let changed = Signal()
    /// Something the reader waited for did not come about.
    let failed = Event<String>()

    var role: PairRole? { member?.role }
    var phase: PairPhase? { member == nil ? nil : state?.phase }
    /// The line stands and the server knows who this is.
    var isBound: Bool { member != nil && status != .connecting }
    /// The line broke, and may come back.
    var isReconnecting: Bool { member != nil && status == .connecting }
    /// Both are there.
    var isPaired: Bool { status == .paired }
    /// One has been opened in this pair.
    var hasBook: Bool { version > 0 }
    /// The book that is open must not be shown on this device any more.
    var isBarred: Bool { manifest?.spreadTable.first.map { isConcealed($0.chapterFolder) } == true }
    /// The leader looks for another book, and may go on with the one before.
    var canReturn: Bool { role == .leader && phase == .selecting && hasBook && !isBarred }

    /// The other one.
    var peer: (id: String, entry: PairPresenceEntry)? {
        guard let member else { return nil }
        return state?.presence.first { $0.key != member.memberId }.map { ($0.key, $0.value) }
    }

    /// Works that this device does not show, and must not send either.
    var isConcealed: (LibraryPath) -> Bool = { _ in false }
    /// What a new pair starts with.
    var firstPage: () async -> PairPageRef? = { nil }

    // MARK: Wiring

    private let url: URL
    private let token: () async -> String?
    /// The last one. Signing out takes it away before the server has heard
    /// that this device leaves.
    private var key: String?
    private let makeTransport: () -> any PairTransporting
    private let load: () -> Member?
    private let save: (Member?) -> Void
    private let window: Double

    private var link: PairLink?
    /// Counts lines; what was begun on another one is over.
    private var generation = 0
    private var waiting: [String: CheckedContinuation<Void, any Error>] = [:]
    /// What to say as soon as the server has said hello, and who waits for it.
    private var entry: (type: String, payload: [String: Any], done: CheckedContinuation<Void, any Error>)?
    private var entryRequest: String?
    private var patience: Task<Void, Never>?
    private var silence: Task<Void, Never>?
    var heardAt = Date.distantPast
    private var retry: Task<Void, Never>?
    private var retries = 0
    private var brokeAt: Date?

    private var held: (epoch: Int, version: Int)?
    private var bundle: Bundle?
    private var saidReady: (epoch: Int, version: Int)?
    private var invitation = 0
    private var memberEpoch = 0
    private var relayEpoch: String?
    private var hasStarted = false
    private var isAway = false
    /// The leader looks for another book while this one stays open.
    private var isBrowsing = false
    /// Nobody asked for the pair of the last launch. If it is gone, nobody
    /// has to know.
    private var isTrying = false
    private var telling: AnyCancellable?
    private var tells = false

    /// `load` and `save`: who this device is in the pair, over launches.
    init(url: URL, token: @escaping () async -> String?,
         transport: @escaping () -> any PairTransporting = { PairSocket() },
         load: @escaping () -> Member?, save: @escaping (Member?) -> Void, window: Double = 300) {
        self.url = url
        self.token = token
        makeTransport = transport
        self.load = load
        self.save = save
        self.window = window
        telling = objectWillChange.sink { [weak self] in self?.tell() }
    }

    /// Once for everything that changes at the same time, and afterwards.
    private func tell() {
        guard !tells else { return }
        tells = true
        Task {
            tells = false
            changed.send()
        }
    }

    // MARK: Coming together

    func create() async throws { try await enter("CREATE") }

    func join(code: String) async throws {
        guard code.wholeMatch(of: /[0-9]{6}/) != nil else { throw PairError.refused("bad_code") }
        try await enter("JOIN", ["code": code])
    }

    /// With whichever other device of the same person looks for one too. When
    /// there are several, `candidates` names them.
    func match(_ one: Candidate? = nil) async throws {
        try await enter("MATCH", one.map { ["pick": $0.id] } ?? [:])
    }

    /// The pair of the last launch, if the server still has it.
    func resumeAtLaunch() {
        guard status == .idle, link == nil, let m = load() else { return }
        member = m
        brokeAt = Date()
        isTrying = true
        resume()
    }

    private func enter(_ type: String, _ payload: [String: Any] = [:]) async throws {
        leave()
        try await open(type, payload)
    }

    private func resume() {
        guard let member else { return }
        Task { try? await open("RESUME", member.credentials) }
    }

    private func open(_ type: String, _ payload: [String: Any]) async throws {
        hangUp()
        trouble = nil
        status = .connecting
        try await withCheckedThrowingContinuation { done in
            entry = (type, payload.merging(PairLink.features) { a, _ in a }, done)
            link = PairLink(makeTransport(), url: url, token: { [weak self, token] in
                let new = await token()
                if let new { self?.key = new }
                return new
            }) { [weak self] l, text in
                guard let self, l === link else { return }
                if let text { hear(text) } else { broken() }
            }
            let g = generation
            patience = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, g == generation else { return }
                broken()
            }
        }
    }

    // MARK: The line

    /// Let go of the line. Whoever waits for an answer gets none.
    private func hangUp(_ why: any Error = CancellationError()) {
        generation += 1
        link?.close()
        link = nil
        for t in [patience, silence, retry] { t?.cancel() }
        retry = nil
        bundle = nil
        saidReady = nil
        relayEpoch = nil
        entryRequest = nil
        let all = Array(waiting.values) + [entry?.done].compactMap { $0 }
        waiting = [:]
        entry = nil
        for w in all { w.resume(throwing: why) }
    }

    private func broken() {
        hangUp(PairError.disconnected)
        guard member != nil else {
            status = .idle
            return
        }
        status = .connecting
        let since = brokeAt ?? Date()
        brokeAt = since
        let pause = [0.5, 1, 2, 5][min(retries, 3)] + .random(in: 0..<0.5)
        retries += 1
        guard Date().timeIntervalSince(since) + pause <= window else { return finish("resume_expired") }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(pause))
            if !Task.isCancelled { self?.resume() }
        }
    }

    private func hear(_ text: String) {
        heardAt = Date()
        // The server sends something every five seconds.
        silence?.cancel()
        silence = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.quiet))
            if !Task.isCancelled { self?.broken() }
        }
        guard let f = PairLink.frame(text) else { return }
        guard f["v"] as? Int == 1 else { return finish("incompatible") }
        // A session that is over may still have something to say.
        if let member, let id = f["sessionId"] as? String, id != member.sessionId { return }
        switch f["type"] as? String {
        case "HELLO": greet()
        case "PING": link?.send(["v": 1, "type": "PONG", "seq": f["seq"] ?? NSNull()])
        case "ACK": accepted(f)
        case "REJECT": refused(f)
        // Whoever has the code was given it.
        case "JOIN_REQUEST": if let id = f["memberId"] as? String { post("APPROVE", ["memberId": id]) }
        case "STATE": PairSnapshot(wire: f).map(follow)
        case "MEMBER_EPOCH": count(f)
        case "INVITE": invited(f["invite"])
        case "MANIFEST": collect(f)
        case "END": finish(f["reason"] as? String ?? "session_lost")
        // The other one left before the book was open. The next one gets it.
        case "ERROR" where f["code"] as? String == "load_cancelled": hasStarted = false
        case "ERROR": fail(f["code"] as? String ?? "error")
        default: break
        }
    }

    private static let quiet = 20.0

    private func fail(_ reason: String) {
        trouble = reason
        failed.send(reason)
    }

    // MARK: Asking

    /// Those that move the book name the round they belong to.
    private static let moving: Set = ["TURN", "GOTO", "SET_OFFSET", "SWAP_SIDES", "OPEN_WORK", "READY"]

    @discardableResult
    private func post(_ type: String, _ payload: [String: Any], epoch: Int? = nil) -> String {
        let id = UUID().uuidString
        var payload = payload
        if let relayEpoch, Self.moving.contains(type) { payload["relayEpoch"] = relayEpoch }
        link?.send(PairLink.request(type, payload, id: id, session: member?.sessionId,
                                    epoch: epoch ?? state?.workEpoch ?? 0, revision: state?.revision ?? 0))
        return id
    }

    /// Returns when the server has agreed.
    private func ask(_ type: String, _ payload: [String: Any]) async throws {
        guard link != nil else { throw PairError.disconnected }
        try await withCheckedThrowingContinuation { waiting[post(type, payload)] = $0 }
    }

    private func greet() {
        guard let e = entry else { return }
        entry = nil
        let id = post(e.type, e.payload)
        entryRequest = id
        waiting[id] = e.done
    }

    private func accepted(_ f: [String: Any]) {
        guard let id = f["requestId"] as? String else { return }
        let done = waiting.removeValue(forKey: id)
        if id == entryRequest {
            entryRequest = nil
            patience?.cancel()
            bind(f["data"] as? [String: Any] ?? [:])
        }
        done?.resume()
    }

    private func refused(_ f: [String: Any]) {
        let reason = f["reason"] as? String ?? "malformed"
        guard let id = f["requestId"] as? String else { return }
        let done = waiting.removeValue(forKey: id)
        if id == entryRequest {
            if member == nil {
                trouble = reason
                hangUp()
                status = .idle
            } else if reason == "resume_in_use" {
                // The server has not noticed yet that the old line is gone.
                broken()
            } else {
                finish(reason == "bad_resume" ? "session_lost" : reason)
            }
        } else {
            // It comes with how things stand.
            if let s = f["snapshot"] as? [String: Any] { PairSnapshot(wire: s).map(follow) }
        }
        done?.resume(throwing: PairError.refused(reason))
    }

    private func bind(_ d: [String: Any]) {
        if d["ambiguous"] as? Bool == true {
            candidates = (d["candidates"] as? [[String: Any]] ?? []).compactMap { c in
                guard let id = c["id"] as? String else { return nil }
                return Candidate(id: id, name: c["leaderName"] as? String ?? "", age: c["ageSec"] as? Int ?? 0)
            }
            hangUp()
            status = .idle
            return
        }
        guard let session = d["sessionId"] as? String, let id = d["memberId"] as? String,
              let role = (d["role"] as? String).flatMap(PairRole.init), let key = d["resumeToken"] as? String else {
            return finish("incompatible")
        }
        let isBack = member != nil
        isTrying = false
        let m = Member(sessionId: session, memberId: id, role: role, resumeToken: key)
        member = m
        save(m)
        code = d["code"] as? String ?? code
        guestToken = d["guestToken"] as? String ?? guestToken
        invited(d["invite"])
        retries = 0
        brokeAt = nil
        // How things stand comes right after this.
        status = isBack && state?.phase != .waiting ? .paired : role == .leader ? .waiting : .pending
        // The server takes whoever comes back for present.
        if isAway { post("SET_ACTIVITY", ["state": "suspended"]) }
        else if isBack, isBrowsing { post("SET_ACTIVITY", ["state": "selecting"]) }
    }

    // MARK: What the server says

    private func invited(_ wire: Any?) {
        guard let i = (wire as? [String: Any]).flatMap(PairInvitation.init(wire:)), i.inviteVersion > invitation else { return }
        invitation = i.inviteVersion
        code = i.code
        guestToken = i.guestToken
    }

    /// Whoever was removed cannot move the book any more: what is sent
    /// afterwards carries a mark that only the others know.
    private func count(_ f: [String: Any]) {
        guard let n = f["memberEpoch"] as? Int, n >= memberEpoch else { return }
        let isNew = n > memberEpoch
        memberEpoch = n
        relayEpoch = (f["relayEpoch"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // What was said with the old mark may have come too late.
        if isNew, relayEpoch != nil, let held {
            saidReady = nil
            ready(held.epoch, held.version)
        }
    }

    private func follow(_ s: PairSnapshot) {
        guard member != nil, s.isNewer(than: state) else { return }
        if let n = s.memberEpoch, n > memberEpoch {
            memberEpoch = n
            relayEpoch = nil
        }
        state = s
        switch s.phase {
        case .waiting: status = role == .leader ? .waiting : .pending
        case .selecting:
            isBrowsing = role == .leader && s.manifestVersion > 0
            status = .paired
        case .loading, .reading:
            isBrowsing = false
            status = .paired
        case .paused: status = .paired
        }
        project()
        start(s)
    }

    /// Find this device's page, once the state and the table it speaks of are
    /// both here. Until then the last page stays.
    private func project() {
        guard let s = state, let role else { return }
        if s.phase == .selecting || s.phase == .waiting { projection = nil }
        guard s.phase != .selecting, s.phase != .waiting, let manifest, let held,
              held == (s.workEpoch, s.manifestVersion),
              let i = s.spreadId.flatMap(manifest.spreadIndex(byId:)) else { return }
        let spread = manifest.spreadTable[i]
        projection = PairProjection(spreadIndex: i, spreadTotal: manifest.spreadTable.count,
                                    ref: PairModel.project(spread: spread, role: role, leaderSide: s.leaderSide).ref,
                                    chapterFolder: spread.chapterFolder)
    }

    /// A new pair opens the book that the leader read last.
    private func start(_ s: PairSnapshot) {
        guard !hasStarted, role == .leader, s.phase == .selecting, s.manifestVersion == 0 else { return }
        let g = generation
        Task {
            let page = await firstPage()
            // Something that was picked in the meantime goes first.
            guard g == generation, !hasStarted else { return }
            hasStarted = true
            guard let page, !isConcealed(page.folder) else { return }
            try? await ask("OPEN_WORK", work(page, ["auto": true]))
        }
    }

    // MARK: The table of spreads

    /// It comes in pieces.
    private struct Bundle {
        var epoch: Int, version: Int
        var digest: String
        var parts: [String?]
    }

    private func collect(_ f: [String: Any]) {
        guard f["kind"] as? String == "manifest-chunk",
              let i = f["index"] as? Int, let count = f["count"] as? Int, (0..<max(count, 0)).contains(i),
              let text = f["data"] as? String, let digest = f["digest"] as? String,
              let epoch = f["workEpoch"] as? Int, let version = f["manifestVersion"] as? Int else { return fail("manifest_error") }
        if let held {
            // Sent again after the line broke.
            if held == (epoch, version) { return ready(epoch, version) }
            if (epoch, version) < held { return }
        }
        var b = bundle ?? Bundle(epoch: epoch, version: version, digest: digest, parts: Array(repeating: nil, count: count))
        if (b.epoch, b.version) != (epoch, version) {
            guard (epoch, version) > (b.epoch, b.version) else { return }
            b = Bundle(epoch: epoch, version: version, digest: digest, parts: Array(repeating: nil, count: count))
        }
        guard b.digest == digest, b.parts.count == count else {
            bundle = nil
            return fail("manifest_error")
        }
        b.parts[i] = text
        bundle = b
        let parts = b.parts.compactMap { $0 }
        guard parts.count == count else { return }
        let g = generation
        Task {
            let m = await Task.detached(priority: .userInitiated) { PairManifest.verified(parts.joined(), digest: digest) }.value
            guard g == generation, let now = bundle, (now.epoch, now.version) == (epoch, version) else { return }
            bundle = nil
            guard let m else { return fail("manifest_error") }
            manifest = m
            held = (epoch, version)
            trouble = nil
            ready(epoch, version)
            project()
        }
    }

    private func ready(_ epoch: Int, _ version: Int) {
        if let s = saidReady, s == (epoch, version) { return }
        saidReady = (epoch, version)
        post("READY", ["manifestVersion": version], epoch: epoch)
    }

    // MARK: What the reader wants

    private var version: Int { state?.manifestVersion ?? 0 }
    /// Both are here with the page in front of them.
    var isReading: Bool { isBound && phase == .reading }

    /// Everything that moves the shared book works only while both read.
    @discardableResult
    private func move(_ type: String, _ payload: [String: Any]) -> Bool {
        guard isReading else { return false }
        post(type, payload.merging(["manifestVersion": version]) { a, _ in a })
        return true
    }

    @discardableResult
    func turn(_ delta: Int) -> Bool {
        move("TURN", ["delta": delta, "crossChapter": true, "fromChapter": projection?.chapterFolder.raw ?? NSNull()])
    }

    @discardableResult
    func go(to page: PairPageRef) -> Bool { move("GOTO", ["page": ["folder": page.folder.raw, "name": page.name]]) }

    /// Which pages face each other: 1 leaves the first one alone.
    @discardableResult
    func setOffset(_ offset: Int) -> Bool { move("SET_OFFSET", ["offset": offset]) }

    @discardableResult
    func swapSides() -> Bool {
        move("SWAP_SIDES", ["leaderSide": (state?.leaderSide == .right ? PairSide.left : .right).rawValue])
    }

    private func work(_ page: PairPageRef, _ more: [String: Any] = [:]) -> [String: Any] {
        ["folder": page.folder.raw, "page": ["folder": page.folder.raw, "name": page.name], "manifestVersion": version]
            .merging(more) { a, _ in a }
    }

    /// The leader has picked another book. False when it cannot be shared.
    @discardableResult
    func open(_ page: PairPageRef) -> Bool {
        guard role == .leader, isBound, isPaired, !isConcealed(page.folder) else { return false }
        hasStarted = true
        trouble = nil
        Task {
            do { try await ask("OPEN_WORK", work(page)) }
            catch PairError.refused(let reason) { fail(reason) }
            catch {}
        }
        return true
    }

    /// The leader goes to look for another book, or comes back to this one.
    func browse(_ on: Bool) {
        guard role == .leader, isBound, isBrowsing != on else { return }
        isBrowsing = on
        post("SET_ACTIVITY", ["state": on ? "selecting" : "active"])
    }

    /// The app is on screen, or no longer.
    func active(_ on: Bool) {
        isAway = !on
        guard isBound else { return on ? hurry() : () }
        // It broke while nobody could notice.
        if on, Date().timeIntervalSince(heardAt) >= Self.quiet { return broken() }
        post("SET_ACTIVITY", ["state": on ? "active" : "suspended"])
        // To the server, a leader who is here is not looking for a book.
        if on, isBrowsing { post("SET_ACTIVITY", ["state": "selecting"]) }
    }

    /// The network is back: no need to wait for the next attempt.
    func hurry() {
        if isReconnecting, retry != nil { resume() }
    }

    /// The other device has to go. The leader stays, with a new code.
    func removePeer() async throws {
        guard let peer else { return }
        try await ask("KICK", ["memberId": peer.id])
    }

    // MARK: Going apart

    /// For good. Unless the server hears of it, the other one waits for
    /// somebody who is gone.
    func leave() {
        save(nil)
        if isBound { post("LEAVE", [:]) }
        // The server speaks every 5 seconds. The line may be dead without
        // anybody knowing yet, so it is said on another one as well.
        if let member, !isBound || Date().timeIntervalSince(heardAt) > 7 {
            resign(member)
        } else if !isBound, let id = entryRequest {
            // Until it has answered it does not know who leaves.
            link?.close(after: id) { PairLink.request("LEAVE", [:], session: ($0["data"] as? [String: Any])?["sessionId"] as? String) }
            link = nil
        }
        reset()
        status = .idle
    }

    /// The line is broken: come back on another one, only to leave. As long as
    /// the server keeps the place.
    private func resign(_ m: Member) {
        let end = (brokeAt ?? Date()).addingTimeInterval(window)
        Task { [token, key, makeTransport, url] in
            var pause = 1.0
            while Date() < end {
                if await PairLink.resign(m, makeTransport(), url: url, key: await token() ?? key) { return }
                try? await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 5)
            }
        }
    }

    /// The line only. The next launch may take it up again.
    func close() {
        reset()
        status = .idle
    }

    private func finish(_ reason: String) {
        let isKnown = !isTrying
        save(nil)
        reset()
        status = isKnown ? .ended(reason) : .idle
    }

    private func reset() {
        hangUp()
        member = nil
        candidates = []
        code = nil
        guestToken = nil
        state = nil
        manifest = nil
        projection = nil
        trouble = nil
        held = nil
        invitation = 0
        memberEpoch = 0
        retries = 0
        brokeAt = nil
        hasStarted = false
        isBrowsing = false
        isTrying = false
    }
}

/// One line to the server. What is said on it goes out in order.
@MainActor
private final class PairLink {
    private let transport: any PairTransporting
    private let out: AsyncStream<String>.Continuation
    private var isOpen = true
    /// With nothing: the line is dead.
    private var heard: ((PairLink, String?) -> Void)?

    init(_ transport: any PairTransporting, url: URL, token: @escaping () async -> String?,
         heard: @escaping (PairLink, String?) -> Void) {
        self.transport = transport
        self.heard = heard
        let (texts, out) = AsyncStream.makeStream(of: String.self)
        self.out = out
        Task {
            let key = await token()
            guard isOpen else { return }
            let frames = await transport.connect(url: url, token: key)
            Task {
                for await t in texts { guard (try? await transport.send(t)) != nil else { break } }
                await transport.close()
            }
            for await f in frames { self.heard?(self, f) }
            self.heard?(self, nil)
        }
    }

    func send(_ frame: [String: Any]) {
        out.yield(String(decoding: (try? JSONSerialization.data(withJSONObject: frame)) ?? Data(), as: UTF8.self))
    }

    /// Once everything has been said, but not much later.
    func close() {
        guard isOpen else { return }
        isOpen = false
        heard = nil
        out.finish()
        Task { [transport] in
            try? await Task.sleep(for: .seconds(3))
            await transport.close()
        }
    }

    /// Stay until `id` has been answered, and say one last thing then.
    func close(after id: String, _ last: @escaping ([String: Any]) -> [String: Any]) {
        heard = { l, text in
            guard let f = text.flatMap(Self.frame) else { return l.close() }
            guard f["requestId"] as? String == id else { return }
            if f["type"] as? String == "ACK" { l.send(last(f)) }
            l.close()
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            close()
        }
    }

    static func frame(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    static var features: [String: Any] { ["features": ["pair-lifecycle-v1"]] }

    static func request(_ type: String, _ payload: [String: Any], id: String = UUID().uuidString, session: String?,
                        epoch: Int = 0, revision: Int = 0) -> [String: Any] {
        ["v": 1, "requestId": id, "sessionId": session ?? NSNull(), "workEpoch": epoch, "baseRevision": revision,
         "type": type, "payload": payload]
    }

    /// Take the place of `m` once more, and give it up. False when it is worth
    /// another try.
    static func resign(_ m: PairStore.Member, _ transport: any PairTransporting, url: URL, key: String?) async -> Bool {
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        let link = PairLink(transport, url: url, token: { key }) { l, text in
            guard let text else { return _ = answer.yield(false) }
            guard let f = frame(text) else { return }
            switch f["type"] as? String {
            case "HELLO": l.send(request("RESUME", m.credentials.merging(features) { a, _ in a }, session: m.sessionId))
            case "ACK":
                l.send(request("LEAVE", [:], session: m.sessionId))
                answer.yield(true)
            // The server may not have noticed yet that the old line is gone.
            case "REJECT": answer.yield(f["reason"] as? String != "resume_in_use")
            default: break
            }
        }
        let patience = Task {
            try? await Task.sleep(for: .seconds(10))
            answer.yield(false)
        }
        defer {
            patience.cancel()
            link.close()
        }
        for await isOver in answers { return isOver }
        return true
    }
}
