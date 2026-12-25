import Foundation

/// A second device in a pair, as far as the server can tell. It takes part and
/// says that it has every book it is told to open.
@MainActor
final class OtherDevice {
    private let line: URLSessionWebSocketTask
    private var session: String?
    private var relay: String?
    /// Where the pair is, by the server's last word.
    private(set) var state: [String: Any] = [:]
    var phase: String? { state["phase"] as? String }
    var spread: String? { state["spreadId"] as? String }

    init(joining code: String) async throws {
        var c = URLComponents(string: UITestSupport.serverURL)!
        // Nothing here may ever take part in someone's reading.
        precondition(c.host == "127.0.0.1" || c.host == "localhost")
        c.scheme = "ws"
        c.path = "/ws/reader-sync"
        var r = URLRequest(url: c.url!)
        r.setValue("Bearer \(UITestSupport.token)", forHTTPHeaderField: "Authorization")
        line = URLSession.shared.webSocketTask(with: r)
        line.maximumMessageSize = 1 << 24
        line.resume()
        Task { [weak self] in
            while let text = try? await self?.next() { self?.hear(text) }
        }
        say("JOIN", ["code": code, "features": ["pair-lifecycle-v1"]])
        guard await sees({ $0.session != nil }) else { throw URLError(.timedOut) }
    }

    func turn(_ delta: Int) {
        say("TURN", ["delta": delta, "crossChapter": true, "manifestVersion": state["manifestVersion"] ?? 0])
    }

    func leave() { say("LEAVE", [:]) }

    func sees(_ isSo: (OtherDevice) -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(15)
        while !isSo(self) {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func next() async throws -> String {
        while true {
            if case .string(let text) = try await line.receive() { return text }
        }
    }

    private func hear(_ text: String) {
        guard let f = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        switch f["type"] as? String {
        case "PING": send(["v": 1, "type": "PONG", "seq": f["seq"] ?? NSNull()])
        case "ACK": if f["request"] as? String == "JOIN" { session = (f["data"] as? [String: Any])?["sessionId"] as? String }
        case "MEMBER_EPOCH": relay = f["relayEpoch"] as? String
        case "STATE": state = f
        case "MANIFEST":
            // They come in order.
            guard let i = f["index"] as? Int, let n = f["count"] as? Int, i == n - 1 else { return }
            say("READY", ["manifestVersion": f["manifestVersion"] ?? 0], epoch: f["workEpoch"] as? Int)
        default: break
        }
    }

    private func say(_ type: String, _ payload: [String: Any], epoch: Int? = nil) {
        var payload = payload
        if let relay, type != "LEAVE" { payload["relayEpoch"] = relay }
        send(["v": 1, "requestId": UUID().uuidString, "sessionId": session ?? NSNull(),
              "workEpoch": epoch ?? state["workEpoch"] as? Int ?? 0, "baseRevision": state["revision"] as? Int ?? 0,
              "type": type, "payload": payload])
    }

    private func send(_ frame: [String: Any]) {
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
        line.send(.string(text)) { _ in }
    }
}
