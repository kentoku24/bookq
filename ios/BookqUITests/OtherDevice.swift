import Foundation

/// A second device in a pair, as far as the server can tell. It takes part,
/// and says that it has every book it is told to open. An actor of its own:
/// it must answer the server's PING while a test keeps the main thread busy.
actor OtherDevice {
    private var line: URLSessionWebSocketTask?
    private var seat: [String: Any] = [:]
    private var relay: String?
    private var refusal: String?
    /// Where the pair is, by the server's last word.
    private var state: [String: Any] = [:]

    private(set) var code: String?
    var phase: String? { state["phase"] as? String }
    var spread: String? { state["spreadId"] as? String }
    /// Goes up with every work that is opened.
    var workEpoch: Int { state["workEpoch"] as? Int ?? 0 }

    // MARK: Entering

    /// Enters the pair of whoever issued `code`.
    static func joining(_ code: String) async throws -> OtherDevice {
        let device = OtherDevice()
        try await device.enter("JOIN", ["code": code])
        return device
    }

    /// Issues a code and waits for somebody to enter it.
    static func issuingACode() async throws -> OtherDevice {
        let device = OtherDevice()
        try await device.enter("CREATE", [:])
        return device
    }

    private func enter(_ type: String, _ payload: [String: Any]) async throws {
        connect()
        say(type, payload.merging(["features": ["pair-lifecycle-v1"]]) { own, _ in own })
        try await until("\(type) is answered") { !$0.seat.isEmpty || $0.refusal != nil }
        if let refusal { throw Problem(what: "\(type) was refused: \(refusal)") }
    }

    // MARK: Reading

    /// Opens `folder` for both at `page` (leader only).
    func share(_ folder: String, page: String) {
        say("OPEN_WORK", ["folder": folder, "page": ["folder": folder, "name": page],
                          "manifestVersion": state["manifestVersion"] ?? 0])
    }

    func turn(_ delta: Int) {
        say("TURN", ["delta": delta, "crossChapter": true,
                     "manifestVersion": state["manifestVersion"] ?? 0])
    }

    /// Waits until the pair is in `phase`, and on `spread` if one is named.
    func reaches(_ phase: String, spread: String? = nil) async throws {
        try await until("\(phase) \(spread ?? "")") {
            $0.phase == phase && (spread == nil || $0.spread == spread)
        }
    }

    /// Waits until both read on another spread than `spread`.
    func leaves(_ spread: String?) async throws {
        try await until("another spread than \(spread ?? "none")") {
            $0.phase == "reading" && $0.spread != spread
        }
    }

    /// Waits until both read a work that was opened after `epoch`.
    func opensAnother(than epoch: Int) async throws {
        try await until("another work") { $0.phase == "reading" && $0.workEpoch > epoch }
    }

    // MARK: The line

    /// The line breaks. The seat is kept.
    func cut() {
        line?.cancel(with: .goingAway, reason: nil)
        line = nil
    }

    /// Takes the seat again, as long as the server keeps it.
    func resume() async throws {
        relay = nil
        for _ in 0..<20 {
            refusal = nil
            cut()
            connect()
            let known = state["revision"] as? Int ?? 0
            say("RESUME", ["memberId": seat["memberId"] ?? "", "features": ["pair-lifecycle-v1"],
                           "resumeToken": seat["resumeToken"] ?? ""])
            try await until("RESUME is answered") {
                $0.refusal != nil || $0.state["revision"] as? Int ?? 0 > known
            }
            guard let refusal else { return }
            // The server has not noticed yet that the old line is gone.
            guard refusal == "resume_in_use" else {
                throw Problem(what: "RESUME was refused: \(refusal)")
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw Problem(what: "the seat was never free")
    }

    func leave() async {
        try? await line?.send(.string(frame("LEAVE", [:])))
        cut()
    }

    // MARK: -

    struct Problem: LocalizedError {
        var what: String
        var errorDescription: String? { what }
    }

    private func until(_ what: String, _ isSo: (isolated OtherDevice) -> Bool) async throws {
        let end = Date().addingTimeInterval(18)
        while !isSo(self) {
            if Date() > end { throw Problem(what: "never: \(what). Refused: \(refusal ?? "no"). State: \(state)") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func connect() {
        var parts = URLComponents(string: UITestSupport.serverURL)!
        // Nothing here may ever take part in someone's reading.
        precondition(parts.host == "127.0.0.1" || parts.host == "localhost")
        parts.scheme = "ws"
        parts.path = "/ws/reader-sync"
        var request = URLRequest(url: parts.url!)
        request.setValue("Bearer \(UITestSupport.testToken)", forHTTPHeaderField: "Authorization")
        let line = URLSession.shared.webSocketTask(with: request)
        line.maximumMessageSize = 1 << 24
        line.resume()
        self.line = line
        Task { [weak self] in
            while let message = try? await line.receive() {
                guard case .string(let text) = message else { continue }
                await self?.hear(text, on: line)
            }
        }
    }

    private func hear(_ text: String, on line: URLSessionWebSocketTask) {
        guard line === self.line,
              let f = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { return }
        switch f["type"] as? String {
        case "PING":
            send(["v": 1, "type": "PONG", "seq": f["seq"] ?? NSNull()])
        case "ACK":
            guard let data = f["data"] as? [String: Any], data["memberId"] != nil else { return }
            seat = data
            if let issued = data["code"] as? String { code = issued }
        case "REJECT":
            refusal = f["reason"] as? String ?? "?"
        case "JOIN_REQUEST":
            say("APPROVE", ["memberId": f["memberId"] ?? ""])
        case "MEMBER_EPOCH":
            relay = f["relayEpoch"] as? String
        case "STATE":
            state = f
        case "MANIFEST":
            // The pieces come in order.
            guard let i = f["index"] as? Int, let n = f["count"] as? Int, i == n - 1 else { return }
            say("READY", ["manifestVersion": f["manifestVersion"] ?? 0],
                epoch: f["workEpoch"] as? Int)
        default:
            break
        }
    }

    private func say(_ type: String, _ payload: [String: Any], epoch: Int? = nil) {
        let text = frame(type, payload, epoch: epoch)
        line?.send(.string(text)) { _ in }
    }

    private func frame(_ type: String, _ payload: [String: Any], epoch: Int? = nil) -> String {
        var payload = payload
        if let relay, ["OPEN_WORK", "TURN", "READY"].contains(type) { payload["relayEpoch"] = relay }
        return Self.json([
            "v": 1, "requestId": UUID().uuidString, "sessionId": seat["sessionId"] ?? NSNull(),
            "workEpoch": epoch ?? workEpoch, "baseRevision": state["revision"] ?? 0,
            "type": type, "payload": payload])
    }

    private func send(_ frame: [String: Any]) {
        line?.send(.string(Self.json(frame))) { _ in }
    }

    private static func json(_ frame: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
    }
}
