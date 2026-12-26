import BookqCore
import Foundation
import UIKit
import XCTest
@testable import Bookq

/// Virtual clock for the pair state machine: nothing in these tests sleeps
/// for five minutes, and C6's "the device slept" case can move wall time
/// without waking waiters.
@MainActor
final class ManualPairClock: PairClock {
    private(set) var current: Date
    private var sleepers: [(id: Int, due: Date, cont: CheckedContinuation<Void, Error>)] = []
    private var nextID = 0

    init(now: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = now
    }

    func now() -> Date { current }

    func sleep(seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        guard seconds > 0 else { return }
        let id = nextID
        nextID += 1
        let due = current.addingTimeInterval(seconds)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                sleepers.append((id, due, cont))
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return }
        let s = sleepers.remove(at: i)
        s.cont.resume(throwing: CancellationError())
    }

    /// Move time forward, waking every waiter due on the way and letting
    /// the resumed work schedule its next wait.
    func advance(by seconds: TimeInterval) async {
        let target = current.addingTimeInterval(seconds)
        for _ in 0..<4 { await Task.yield() }
        var guardCount = 0
        while guardCount < 3000 {
            guardCount += 1
            let due = sleepers.filter { $0.due <= target }
                .sorted { $0.due < $1.due }
            guard let next = due.first else { break }
            if next.due > current { current = next.due }
            sleepers.removeAll { $0.id == next.id }
            next.cont.resume()
            try? await Task.sleep(nanoseconds: 200_000)
            for _ in 0..<6 { await Task.yield() }
        }
        if target > current { current = target }
        for _ in 0..<10 { await Task.yield() }
    }

    /// Advance wall time without waking anyone (a sleeping device).
    func jump(by seconds: TimeInterval) {
        current = current.addingTimeInterval(seconds)
    }
}

/// One physical pair connection, tied to its own id in the hub so closing
/// a dead link can never touch its replacement.
actor PairWireSocket: PairTransporting {
    private let hub: PairWire
    private let id: Int

    init(hub: PairWire, id: Int) {
        self.hub = hub
        self.id = id
    }

    func connect(url: URL, token: String?) -> AsyncStream<PairSocket.Event> {
        hub.connect(id: id)
    }

    func send(_ text: String) async throws {
        try await hub.send(text, id: id)
    }

    func closeSocket() {
        hub.close(id: id)
    }
}

/// Scriptable pair hub. Every `connect` yields `.open` and (unless
/// disabled) a `HELLO`; tests replay server frames and inspect outbound.
final class PairWire: @unchecked Sendable {
    private static let hello =
        #"{"v":1,"type":"HELLO"}"#

    private struct Connection {
        var continuation: AsyncStream<PairSocket.Event>.Continuation?
        let index: Int
    }

    private let lock = NSLock()
    private var autoHello: Bool
    private var failAllFlag = false
    private var failNextCount = 0
    private var queued: [String] = []
    private var connections: [Int: Connection] = [:]
    private var latestID: Int?
    private var nextID = 0
    private var connectionSent: [[String]] = []
    private var connectCountValue = 0
    private var sentRaw: [String] = []
    private var closeCountValue = 0
    private var failNextSendCount = 0
    private var holdNextSendCount = 0
    private var heldSendCountValue = 0
    private var heldSendContinuations: [CheckedContinuation<Void, Never>] = []

    private struct SendFailure: Error {}

    init(autoHello: Bool = true) {
        self.autoHello = autoHello
    }

    func makeTransport() -> PairTransporting {
        lock.lock()
        nextID += 1
        let id = nextID
        lock.unlock()
        return PairWireSocket(hub: self, id: id)
    }

    func setAutoHello(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        autoHello = on
    }

    func failNextConnects(_ n: Int) {
        lock.lock(); defer { lock.unlock() }
        failNextCount = n
    }

    func failAll(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        failAllFlag = on
    }

    /// The next n outbound sends throw before reaching the recorded wire —
    /// the client must treat them as never transmitted.
    func failNextSends(_ n: Int) {
        lock.lock(); defer { lock.unlock() }
        failNextSendCount = n
    }

    /// Suspend the next n outbound sends inside the transport. Tests use
    /// this to interleave an account/server switch before a detached LEAVE
    /// completes, then release them explicitly.
    func holdNextSends(_ n: Int) {
        lock.lock(); defer { lock.unlock() }
        holdNextSendCount = n
    }

    var heldSendCount: Int {
        lock.lock(); defer { lock.unlock() }
        return heldSendCountValue
    }

    func releaseHeldSends() {
        lock.lock()
        let continuations = heldSendContinuations
        heldSendContinuations.removeAll()
        heldSendCountValue = 0
        lock.unlock()
        for continuation in continuations { continuation.resume() }
    }

    var connectCount: Int {
        lock.lock(); defer { lock.unlock() }
        return connectCountValue
    }

    var closeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return closeCountValue
    }

    func connect(id: Int) -> AsyncStream<PairSocket.Event> {
        let (stream, cont) = AsyncStream.makeStream(of: PairSocket.Event.self)
        lock.lock()
        connectCountValue += 1
        let fail = failAllFlag || failNextCount > 0
        if failNextCount > 0 { failNextCount -= 1 }
        let index = connectionSent.count
        connectionSent.append([])
        if fail {
            connections.removeValue(forKey: id)
            lock.unlock()
            cont.yield(.failed("connect failed"))
            cont.finish()
            return stream
        }
        connections[id] = Connection(continuation: cont, index: index)
        latestID = id
        let hello = autoHello
        let toFlush = queued
        queued.removeAll()
        lock.unlock()
        cont.yield(.open)
        if hello { cont.yield(.frame(Self.hello)) }
        for text in toFlush { cont.yield(.frame(text)) }
        return stream
    }

    private func consumeSendFailure() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard failNextSendCount > 0 else { return false }
        failNextSendCount -= 1
        return true
    }

    private func registerHeldSend(
        _ continuation: CheckedContinuation<Void, Never>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard holdNextSendCount > 0 else { return false }
        holdNextSendCount -= 1
        heldSendCountValue += 1
        heldSendContinuations.append(continuation)
        return true
    }

    private func recordSend(_ text: String, id: Int) {
        lock.lock(); defer { lock.unlock() }
        sentRaw.append(text)
        if let index = connections[id]?.index ?? activeIndexLocked() {
            connectionSent[index].append(text)
        }
    }

    func send(_ text: String, id: Int) async throws {
        if consumeSendFailure() { throw SendFailure() }
        await withCheckedContinuation { continuation in
            if !registerHeldSend(continuation) {
                continuation.resume()
            }
        }
        recordSend(text, id: id)
    }

    private func activeIndexLocked() -> Int? {
        latestID.flatMap { connections[$0]?.index }
            ?? (connectionSent.isEmpty ? nil : connectionSent.count - 1)
    }

    func close(id: Int) {
        lock.lock()
        closeCountValue += 1
        let c = connections.removeValue(forKey: id)?.continuation
        let latest = latestID
        lock.unlock()
        c?.yield(.closed(code: 1000, reason: "closed"))
        c?.finish()
        _ = latest
    }

    func emit(_ text: String) {
        lock.lock()
        let id = latestID
        let c = id.flatMap { connections[$0]?.continuation }
        if c == nil { queued.append(text) }
        lock.unlock()
        c?.yield(.frame(text))
    }

    func drop() {
        lock.lock()
        let id = latestID
        let c = id.flatMap { connections[$0]?.continuation }
        if let id { connections.removeValue(forKey: id) }
        lock.unlock()
        c?.yield(.failed("drop"))
        c?.finish()
    }

    func sent() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return sentRaw
    }

    func perConnectionSent() -> [[String]] {
        lock.lock(); defer { lock.unlock() }
        return connectionSent
    }
}

/// App-level pair test harness: an AppModel wired to a virtual clock and
/// a scripted transport, with helpers for the server's bind/manifest/STATE
/// frames.
@MainActor
final class PairHarness {
    struct BuiltManifest {
        var obj: [String: Any]
        var digest: String
    }

    let clock: ManualPairClock
    let wire: PairWire
    let model: AppModel
    let host: String
    let serverURL: URL
    var email: String

    init(email: String = "a@x", autoHello: Bool = true,
         initialOnline: Bool = true) {
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
        // A unique 127.x.y.z host is loopback for AppConfig's http rule
        // and keeps each test's account/pair/image scope isolated.
        host = "127.\(Int.random(in: 1...254)).\(Int.random(in: 1...254)).\(Int.random(in: 1...254))"
        self.email = email
        serverURL = URL(string: "http://\(host)")!
        clock = ManualPairClock()
        let wire = PairWire(autoHello: autoHello)
        self.wire = wire
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        cfg.urlCache = nil
        let model = AppModel(pairTransportFactory: { wire.makeTransport() },
                             clock: clock,
                             sessionConfiguration: cfg)
        self.model = model
        model.config.serverURLString = serverURL.absoluteString
        model.auth.testSeed(Self.tokenPair(email: email, origin: serverURL),
                            origin: serverURL)
        model.didLogin()
        if initialOnline { model.online.reportSuccess() }
        installDefaultStub()
    }

    func installDefaultStub() {
        let png = Self.tinyPNG()
        StubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/folder-visibility" {
                return StubURLProtocol.json(["owner": "o", "revision": 1,
                                             "hiddenRoots": [String]()])
            }
            if path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": "x",
                                             "images": ["p1.png", "p2.png"]])
            }
            if path == "/api/v1/reading-positions" && req.httpMethod == "GET" {
                return StubURLProtocol.json(["positions": [Any]()])
            }
            if path.hasPrefix("/view/") || path.hasPrefix("/image/") ||
                path.hasPrefix("/thumb/") {
                return StubURLProtocol.Response(
                    status: 200,
                    body: png,
                    headers: ["Content-Type": "image/png"])
            }
            return StubURLProtocol.json(["status": "ok"])
        }
    }

    static func tinyPNG() -> Data {
        let size = CGSize(width: 2, height: 3)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.darkGray.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    static func tokenPair(email: String, origin: URL) -> TokenPair {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let token = b64(#"{"alg":"none","typ":"JWT"}"#) + "."
            + b64(#"{"sub":"\#(email)","name":"Pair Test","exp":4102444800}"#)
            + ".x"
        return TokenPair(TokenPairResponse(access_token: token,
                                           token_type: "Bearer",
                                           expires_in: 3600,
                                           refresh_token: "rt"),
                         origin: origin.absoluteString)
    }

    var persistKey: String {
        "bookq.pairSync.v2.\(host)|\(email)"
    }

    func cleanup() {
        wire.releaseHeldSends()
        model.pair.accountChanged()
        ImagePipeline.shared.reset()
        StubURLProtocol.reset()
        UserDefaults.standard.removeObject(forKey: "serverURL")
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("bookq.pairSync.v2.\(host)|") ||
              key.hasPrefix("bookq.pairSync.v1.") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static func json(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(decoding: data, as: UTF8.self)
    }

    static func deployed(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    func emit(_ frame: [String: Any]) {
        wire.emit(Self.json(frame))
    }

    func emitAck(_ frame: [String: Any], request: String,
                 data: [String: Any]) {
        let rid = frame["requestId"] as? String ?? ""
        emit(["v": 1, "type": "ACK", "requestId": rid,
              "request": request, "data": data])
    }

    func waitUntil(timeout: TimeInterval = 5,
                   _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    func waitUntilAsync(timeout: TimeInterval = 5,
                        _ condition: @escaping @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }

    func frames() -> [[String: Any]] {
        wire.sent().map(Self.deployed)
    }

    func frames(_ type: String) -> [[String: Any]] {
        frames().filter { $0["type"] as? String == type }
    }

    func waitForSent(_ type: String, count: Int = 1,
                     timeout: TimeInterval = 5) async -> [String: Any] {
        let ok = await waitUntil(timeout: timeout) {
            self.frames(type).count >= count
        }
        if !ok {
            XCTFail("expected \(count) \(type) frame(s)")
        }
        return frames(type).last ?? [:]
    }

    func bindData(role: PairRole, sessionId: String = "s1",
                  resumeToken: String? = nil) -> [String: Any] {
        [
            "sessionId": sessionId,
            "memberId": role == .leader ? "m1" : "m2",
            "role": role.rawValue,
            "resumeToken": resumeToken ?? (role == .leader ? "rt1" : "rt2"),
            "code": "123456",
        ]
    }

    /// CREATE (leader) or JOIN (follower), with HELLO handled by PairWire.
    func bind(role: PairRole, code: String = "123456") async throws {
        if role == .leader {
            let task = Task { @MainActor in try await self.model.pair.create() }
            let frame = await waitForSent("CREATE")
            emitAck(frame, request: "CREATE", data: bindData(role: role))
            try await task.value
        } else {
            let task = Task { @MainActor in
                try await self.model.pair.join(code: code)
            }
            let frame = await waitForSent("JOIN")
            emitAck(frame, request: "JOIN", data: bindData(role: role))
            try await task.value
        }
        _ = await waitUntil { self.model.pair.member != nil }
    }

    func buildManifest(folder: String, pages: [String]) -> BuiltManifest {
        let refs: [[String: Any]] = pages.map {
            ["folder": folder, "name": $0]
        }
        var spreads: [[String: Any]] = []
        var i = 0
        var idx = 0
        while i < max(pages.count, 1) {
            let right: [String: Any] = [
                "folder": folder, "name": i < pages.count ? pages[i] : "p1.png",
            ]
            var s: [String: Any] = [
                "id": "s\(idx)", "chapterFolder": folder, "right": right,
            ]
            if i + 1 < pages.count {
                s["left"] = ["folder": folder, "name": pages[i + 1]]
            } else {
                s["left"] = NSNull()
            }
            spreads.append(s)
            i += 2
            idx += 1
        }
        let content: [String: Any] = [
            "v": 1,
            "folder": folder,
            "offset": 1,
            "initial": ["spreadId": "s0"],
            "chapters": [[
                "name": "ch",
                "folder": folder,
                "pages": refs,
            ]],
            "pageRefs": refs,
            "spreadTable": spreads,
        ]
        let digest = CanonicalJSON.manifestDigest(content) ?? "sha256:bad"
        var obj = content
        obj["digest"] = digest
        return BuiltManifest(obj: obj, digest: digest)
    }

    func emitManifest(_ built: BuiltManifest, epoch: Int = 1, mv: Int = 1,
                      sessionId: String = "s1") {
        let data = try! JSONSerialization.data(withJSONObject: built.obj)
        let text = String(decoding: data, as: UTF8.self)
        emit([
            "v": 1, "type": "MANIFEST", "kind": "manifest-chunk",
            "sessionId": sessionId, "workEpoch": epoch,
            "manifestVersion": mv, "digest": built.digest,
            "index": 0, "count": 1, "data": text,
        ])
    }

    func presence(leader: String = "active",
                  follower: String = "active") -> [String: Any] {
        [
            "m1": ["role": "leader", "status": leader, "name": "iPhone",
                   "ready": true],
            "m2": ["role": "follower", "status": follower, "name": "iPad",
                   "ready": true],
        ]
    }

    func stateFrame(rev: Int, epoch: Int = 1, mv: Int = 1,
                    phase: String = "reading", spreadId: String? = "s0",
                    offset: Int = 0, leaderSide: String = "right",
                    presence: [String: Any]? = nil,
                    sessionId: String = "s1") -> [String: Any] {
        var f: [String: Any] = [
            "v": 1, "type": "STATE", "sessionId": sessionId,
            "revision": rev, "workEpoch": epoch,
            "manifestVersion": mv, "phase": phase,
            "offset": offset, "leaderSide": leaderSide,
            "dataPlane": "server-ws",
            "presence": presence ?? self.presence(),
        ]
        f["spreadId"] = spreadId ?? NSNull()
        return f
    }

    @discardableResult
    func establishReading(role: PairRole = .leader,
                          folder: String = "Works/Vol1",
                          pages: [String] = ["p1.png", "p2.png"],
                          stateRev: Int = 10,
                          epoch: Int = 1,
                          manifestVersion: Int = 1,
                          offset: Int = 0,
                          phase: String = "reading",
                          spreadId: String = "s0",
                          leaderSide: String = "right",
                          presence: [String: Any]? = nil) async throws
        -> BuiltManifest {
        let built = buildManifest(folder: folder, pages: pages)
        try await bind(role: role)
        emitManifest(built, epoch: epoch, mv: manifestVersion)
        _ = await waitForSent("READY")
        emit(stateFrame(rev: stateRev, epoch: epoch,
                        mv: manifestVersion, phase: phase,
                        spreadId: spreadId, offset: offset,
                        leaderSide: leaderSide, presence: presence))
        _ = await waitUntil {
            self.model.pair.status == .paired &&
                (phase != "reading" || self.model.pair.projection != nil)
        }
        return built
    }

    func makeDownloaded(_ path: String, names: [String] = ["p1.png"]) {
        model.offline.testPut(OfflineStore.LeafRecord(
            folder: path, pageCount: names.count, cachedCount: names.count,
            bytes: 10, thumb: nil, names: names, addedAt: 0, lastReadAt: 0))
    }
}
