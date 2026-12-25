import Foundation

/// A second device in a pair, as far as the server can tell. It takes
/// part, says READY when a manifest arrives, can create a pair or join
/// one, can lose its line and RESUME, and can leave.
@MainActor
final class OtherDevice {
    private let serverURL: URL
    private var line: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var generation = 0
    private var greeted = false

    private var session: String?
    private var memberId: String?
    private var resumeToken: String?
    private var role: String?
    private var relay: String?
    private(set) var code: String?
    /// Where the pair is, by the server's last word.
    private(set) var state: [String: Any] = [:]
    private(set) var stateGeneration = 0

    private var waiters: [String: CheckedContinuation<[String: Any], Never>] = [:]
    private var chunkKey = ""
    private var chunkParts: [String?] = []
    private var manifestChapters: [String: String] = [:]

    var phase: String? { state["phase"] as? String }
    var spread: String? { state["spreadId"] as? String }
    var workEpoch: Int? { state["workEpoch"] as? Int }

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
        line = task
        generation += 1
        let gen = generation
        greeted = false
        receiveTask = Task { [weak self, weak task] in
            while !Task.isCancelled {
                guard let self, let task else { return }
                guard let text = await self.next(task) else { return }
                guard gen == self.generation else { return }
                self.hear(text)
            }
        }
        task.resume()
        let deadline = Date().addingTimeInterval(10)
        while !greeted && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private func next(_ task: URLSessionWebSocketTask) async -> String? {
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
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        line?.cancel(with: .normalClosure, reason: nil)
        line = nil
        greeted = false
        let ws = waiters
        waiters.removeAll()
        for c in ws.values { c.resume(returning: [:]) }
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
        guard let memberId, let resumeToken else {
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
        let task = line
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.line === task else { return }
            self.closeCurrentLine()
        }
    }

    // MARK: - Pair actions

    /// Share a work (leader only). `page` is a file name in `folder`.
    func openWork(folder: String, page: String) async throws {
        let mv = state["manifestVersion"] as? Int ?? 0
        let ack = await ask("OPEN_WORK", [
            "folder": folder,
            "page": ["folder": folder, "name": page],
            "manifestVersion": mv,
        ])
        guard ack["type"] as? String == "ACK" else {
            throw URLError(.badServerResponse)
        }
        guard await sees({ $0.phase == "reading" }, timeout: 20) else {
            throw URLError(.timedOut)
        }
    }

    func turn(_ delta: Int) {
        let from = (state["spreadId"] as? String).flatMap {
            manifestChapters[$0]
        }
        say("TURN", [
            "delta": delta, "crossChapter": true,
            "fromChapter": from ?? NSNull(),
            "manifestVersion": state["manifestVersion"] as? Int ?? 0,
        ])
    }

    func sees(_ isSo: @escaping (OtherDevice) -> Bool,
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
        if let s = data["sessionId"] as? String { session = s }
        if let m = data["memberId"] as? String { memberId = m }
        if let r = data["role"] as? String { role = r }
        if let t = data["resumeToken"] as? String { resumeToken = t }
        if let c = data["code"] as? String { code = c }
    }

    private func makeFrame(_ type: String, _ payload: [String: Any],
                           rid: String, epoch: Int? = nil) -> [String: Any] {
        var payload = payload
        if let relay, Self.sequenced.contains(type) {
            payload["relayEpoch"] = relay
        }
        let sid: Any
        if type == "CREATE" || type == "JOIN" || type == "MATCH" {
            sid = NSNull()
        } else {
            sid = session ?? NSNull()
        }
        return [
            "v": 1, "requestId": rid, "sessionId": sid,
            "workEpoch": epoch ?? state["workEpoch"] as? Int ?? 0,
            "baseRevision": state["revision"] as? Int ?? 0,
            "type": type, "payload": payload,
        ]
    }

    private func ask(_ type: String, _ payload: [String: Any]) async
        -> [String: Any] {
        let rid = UUID().uuidString
        let frame = makeFrame(type, payload, rid: rid)
        let result: [String: Any] = await withCheckedContinuation {
            (cont: CheckedContinuation<[String: Any], Never>) in
            waiters[rid] = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                if let c = self.waiters.removeValue(forKey: rid) {
                    c.resume(returning: [:])
                }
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
        guard let line else {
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
            greeted = true
        case "PING":
            sendFrame(["v": 1, "type": "PONG",
                       "seq": f["seq"] ?? NSNull()])
        case "ACK", "REJECT":
            if let rid = f["requestId"] as? String,
               let cont = waiters.removeValue(forKey: rid) {
                cont.resume(returning: f)
            }
        case "MEMBER_EPOCH":
            relay = f["relayEpoch"] as? String
        case "JOIN_REQUEST":
            if role == "leader", let id = f["memberId"] as? String {
                say("APPROVE", ["memberId": id])
            }
        case "STATE":
            state = f
            stateGeneration += 1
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
              let mv = f["manifestVersion"] as? Int else { return }
        let key = "\(epoch)|\(mv)"
        if chunkKey != key || chunkParts.count != count {
            chunkKey = key
            chunkParts = [String?](repeating: nil, count: count)
        }
        guard index >= 0, index < count else { return }
        chunkParts[index] = text
        let parts = chunkParts.compactMap { $0 }
        guard parts.count == count else { return }
        let joined = parts.joined()
        if let data = joined.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any],
           let spreads = obj["spreadTable"] as? [[String: Any]] {
            for s in spreads {
                if let id = s["id"] as? String,
                   let folder = s["chapterFolder"] as? String {
                    manifestChapters[id] = folder
                }
            }
        }
        chunkKey = ""
        chunkParts = []
        say("READY", ["manifestVersion": mv], epoch: epoch)
    }
}
