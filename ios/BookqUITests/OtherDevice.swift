import Foundation

/// A second device in a pair, as far as the server can tell. It takes
/// part, says READY when a manifest arrives, can create a pair or join
/// one, can lose its line and RESUME, and can leave.
///
/// Its WebSocket loop is deliberately independent of the main actor: it
/// must answer server PINGs and approve a JOIN_REQUEST while XCUITest is
/// blocked in a synchronous query on the test's main thread.
final class OtherDevice: @unchecked Sendable {
    private let serverURL: URL
    private let lock = NSLock()

    private var line: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var generation = 0
    private var greeted = false

    private var session: String?
    private var memberId: String?
    private var resumeToken: String?
    private var role: String?
    private var relay: String?
    private var _code: String?
    private var _state: [String: Any] = [:]
    private var _stateGeneration = 0

    private var waiters: [String: CheckedContinuation<[String: Any], Never>] = [:]
    private var chunkKey = ""
    private var chunkParts: [String?] = []
    private var manifestChapters: [String: String] = [:]

    var code: String? { locked { _code } }
    var phase: String? { locked { _state["phase"] as? String } }
    var spread: String? { locked { _state["spreadId"] as? String } }
    var workEpoch: Int? { locked { _state["workEpoch"] as? Int } }
    var stateGeneration: Int { locked { _stateGeneration } }
    var state: [String: Any] { locked { _state } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func endpoint() throws -> URL {
        guard var c = URLComponents(string: UITestSupport.serverURL) else {
            throw URLError(.badURL)
        }
        // Nothing here may ever take part in someone's reading.
        precondition(c.host == "127.0.0.1" || c.host == "localhost")
        c.scheme = "ws"
        c.path = "/ws/reader-sync"
        guard let url = c.url else { throw URLError(.badURL) }
        return url
    }

    private init(serverURL: URL) {
        self.serverURL = serverURL
    }

    /// Make a pair as its leader and return with the six-digit code.
    static func leader() async throws -> OtherDevice {
        let device = OtherDevice(serverURL: try endpoint())
        await device.connectLine()
        let ack = await device.ask("CREATE",
                                   ["features": ["pair-lifecycle-v1"]])
        guard ack["type"] as? String == "ACK",
              let data = ack["data"] as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        device.adoptBind(data)
        guard device.code != nil else { throw URLError(.badServerResponse) }
        return device
    }

    init(joining code: String) async throws {
        serverURL = try Self.endpoint()
        await connectLine()
        let ack = await ask("JOIN", ["code": code,
                                     "features": ["pair-lifecycle-v1"]])
        guard ack["type"] as? String == "ACK",
              let data = ack["data"] as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        adoptBind(data)
        guard session != nil else { throw URLError(.badServerResponse) }
    }

    // MARK: - Line

    private func connectLine() async {
        closeCurrentLine()
        var r = URLRequest(url: serverURL)
        r.setValue("Bearer \(UITestSupport.token)",
                   forHTTPHeaderField: "Authorization")
        let task = URLSession.shared.webSocketTask(with: r)
        task.maximumMessageSize = 1 << 24
        let gen = locked { () -> Int in
            line = task
            generation += 1
            greeted = false
            return generation
        }
        receiveTask = Task.detached { [weak self, weak task] in
            while !Task.isCancelled {
                guard let self, let task else { return }
                guard let text = await Self.next(task) else { return }
                let current = self.locked { gen == self.generation }
                guard current else { return }
                self.hear(text)
            }
        }
        task.resume()
        let deadline = Date().addingTimeInterval(10)
        while !locked({ greeted }) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private static func next(_ task: URLSessionWebSocketTask) async -> String? {
        do {
            while true {
                switch try await task.receive() {
                case .string(let text): return text
                case .data(let data):
                    return String(decoding: data, as: UTF8.self)
                @unknown default: continue
                }
            }
        } catch {
            return nil
        }
    }

    private func closeCurrentLine() {
        let (task, waiting): (URLSessionWebSocketTask?, [CheckedContinuation<[String: Any], Never>]) =
            locked {
                generation += 1
                receiveTask?.cancel()
                receiveTask = nil
                let t = line
                line = nil
                greeted = false
                let ws = Array(waiters.values)
                waiters.removeAll()
                return (t, ws)
            }
        task?.cancel(with: .normalClosure, reason: nil)
        for c in waiting { c.resume(returning: [:]) }
    }

    /// Lose the line without saying LEAVE — the server holds the seat for
    /// the resume window, as when an app is killed or a network drops.
    func cut() {
        closeCurrentLine()
    }

    /// Come back on a new line with the saved seat.
    func resume() async throws {
        let before = stateGeneration
        await connectLine()
        let creds = locked { (memberId, resumeToken) }
        guard let memberId = creds.0, let resumeToken = creds.1 else {
            throw URLError(.badServerResponse)
        }
        let ack = await ask("RESUME", [
            "memberId": memberId, "resumeToken": resumeToken,
            "features": ["pair-lifecycle-v1"],
        ])
        guard ack["type"] as? String == "ACK" else {
            throw URLError(.badServerResponse)
        }
        guard await sees({ $0.stateGeneration > before &&
            $0.phase == "reading" }, timeout: 20) else {
            throw URLError(.timedOut)
        }
    }

    func leave() {
        say("LEAVE", [:])
        let task = locked { line }
        Task.detached { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self else { return }
            let same = self.locked { self.line === task }
            if same { self.closeCurrentLine() }
        }
    }

    // MARK: - Pair actions

    /// Share a work (leader only). `page` is a file name in `folder`.
    func openWork(folder: String, page: String) async throws {
        let before = stateGeneration
        let mv = locked { _state["manifestVersion"] as? Int ?? 0 }
        let ack = await ask("OPEN_WORK", [
            "folder": folder,
            "page": ["folder": folder, "name": page],
            "manifestVersion": mv,
        ])
        guard ack["type"] as? String == "ACK" else {
            throw URLError(.badServerResponse)
        }
        guard await sees({ $0.stateGeneration > before &&
            $0.phase == "reading" }, timeout: 20) else {
            throw URLError(.timedOut)
        }
    }

    func turn(_ delta: Int) {
        let info = locked {
            (_state["spreadId"] as? String,
             _state["manifestVersion"] as? Int ?? 0)
        }
        let from = info.0.flatMap { manifestChapters[$0] }
        say("TURN", [
            "delta": delta, "crossChapter": true,
            "fromChapter": from ?? NSNull(),
            "manifestVersion": info.1,
        ])
    }

    func sees(_ isSo: @escaping @Sendable (OtherDevice) -> Bool,
              timeout: TimeInterval = 15) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !isSo(self) {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    // MARK: - Wire

    private static let sequenced: Set<String> = [
        "TURN", "GOTO", "SET_OFFSET", "SWAP_SIDES",
        "OPEN_WORK", "READY", "APPLIED",
    ]

    private func adoptBind(_ data: [String: Any]) {
        locked {
            if let s = data["sessionId"] as? String { session = s }
            if let m = data["memberId"] as? String { memberId = m }
            if let r = data["role"] as? String { role = r }
            if let t = data["resumeToken"] as? String { resumeToken = t }
            if let c = data["code"] as? String { _code = c }
        }
    }

    private func makeFrame(_ type: String, _ payload: [String: Any],
                           rid: String, epoch: Int? = nil) -> [String: Any] {
        var payload = payload
        let snapshot = locked {
            (relay, session, _state["workEpoch"] as? Int ?? 0,
             _state["revision"] as? Int ?? 0)
        }
        if let relay = snapshot.0, Self.sequenced.contains(type) {
            payload["relayEpoch"] = relay
        }
        let sid: Any
        if type == "CREATE" || type == "JOIN" || type == "MATCH" {
            sid = NSNull()
        } else {
            sid = snapshot.1 ?? NSNull()
        }
        return [
            "v": 1, "requestId": rid, "sessionId": sid,
            "workEpoch": epoch ?? snapshot.2,
            "baseRevision": snapshot.3,
            "type": type, "payload": payload,
        ]
    }

    private func ask(_ type: String, _ payload: [String: Any]) async
        -> [String: Any] {
        let rid = UUID().uuidString
        let frame = makeFrame(type, payload, rid: rid)
        let result: [String: Any] = await withCheckedContinuation {
            (cont: CheckedContinuation<[String: Any], Never>) in
            locked { waiters[rid] = cont }
            Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                let c = self.locked { self.waiters.removeValue(forKey: rid) }
                c?.resume(returning: [:])
            }
            sendFrame(frame)
        }
        return result
    }

    private func say(_ type: String, _ payload: [String: Any],
                     epoch: Int? = nil) {
        sendFrame(makeFrame(type, payload, rid: UUID().uuidString,
                            epoch: epoch))
    }

    private func sendFrame(_ frame: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: data, encoding: .utf8) else { return }
        guard let line = locked({ line }) else {
            // A cut line must not swallow frames meant for the new one.
            return
        }
        line.send(.string(text)) { _ in }
    }

    private func hear(_ text: String) {
        guard let data = text.data(using: .utf8),
              let f = try? JSONSerialization.jsonObject(with: data)
                      as? [String: Any],
              let type = f["type"] as? String else { return }
        switch type {
        case "HELLO":
            locked { greeted = true }
        case "PING":
            sendFrame(["v": 1, "type": "PONG",
                       "seq": f["seq"] ?? NSNull()])
        case "ACK", "REJECT":
            if let rid = f["requestId"] as? String {
                let c = locked { waiters.removeValue(forKey: rid) }
                c?.resume(returning: f)
            }
        case "MEMBER_EPOCH":
            locked { relay = f["relayEpoch"] as? String }
        case "JOIN_REQUEST":
            let r = locked { role }
            if r == "leader", let id = f["memberId"] as? String {
                say("APPROVE", ["memberId": id])
            }
        case "STATE":
            locked {
                _state = f
                _stateGeneration += 1
            }
        case "MANIFEST":
            collectManifest(f)
        default:
            break
        }
    }

    private func collectManifest(_ f: [String: Any]) {
        guard (f["kind"] as? String) == "manifest-chunk",
              let index = f["index"] as? Int, let count = f["count"] as? Int,
              let text = f["data"] as? String,
              let epoch = f["workEpoch"] as? Int,
              let mv = f["manifestVersion"] as? Int,
              index >= 0, index < count else { return }
        let complete = locked { () -> String? in
            let key = "\(epoch)|\(mv)"
            if chunkKey != key || chunkParts.count != count {
                chunkKey = key
                chunkParts = [String?](repeating: nil, count: count)
            }
            chunkParts[index] = text
            let parts = chunkParts.compactMap { $0 }
            guard parts.count == count else { return nil }
            chunkKey = ""
            chunkParts = []
            return parts.joined()
        }
        guard let joined = complete else { return }
        if let data = joined.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any],
           let spreads = obj["spreadTable"] as? [[String: Any]] {
            locked {
                for s in spreads {
                    if let id = s["id"] as? String,
                       let folder = s["chapterFolder"] as? String {
                        manifestChapters[id] = folder
                    }
                }
            }
        }
        say("READY", ["manifestVersion": mv], epoch: epoch)
    }
}
