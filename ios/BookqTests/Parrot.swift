import Foundation
import Network

/// A server that says what it was told to, or nothing at all, and remembers
/// what it was asked.
final class Parrot: @unchecked Sendable {
    struct Question: Sendable {
        /// "GET /… HTTP/1.1"
        var line: String
        /// With the names in small letters.
        var headers: [String: String]
        var body: Data
    }

    /// `nil`: keeps them waiting.
    typealias Answer = @Sendable (Question) async -> Data?

    let url: URL
    private let queue = DispatchQueue(label: "parrot")
    private let listener: NWListener
    private let answer: Answer
    private var open: [NWConnection] = []
    private var requests: [String] = []

    static func http(_ status: Int, _ body: Data = Data(), _ headers: [String: String] = [:]) -> Data {
        let more = headers.map { "\($0): \($1)\r\n" }.joined()
        return Data("HTTP/1.1 \(status) -\r\nContent-Length: \(body.count)\r\n\(more)Connection: close\r\n\r\n".utf8) + body
    }

    convenience init(status: Int, _ body: Data = Data()) throws {
        try self.init(answer: Self.http(status, body))
    }

    /// The same to everyone. `nil`: keeps everyone waiting.
    convenience init(answer: Data?) throws { try self.init { _ in answer } }

    init(_ answer: @escaping Answer) throws {
        self.answer = answer
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        nonisolated(unsafe) var accept: ((NWConnection) -> Void)?
        listener.newConnectionHandler = { accept?($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let own = listener.port else { throw URLError(.cannotConnectToHost) }
        // Everyone gets an account of their own on the device.
        url = URL(string: "http://127.0.0.1:\(own.rawValue)/\(UUID().uuidString)")!
        accept = { [weak self] in self?.join($0) }
    }

    deinit { listener.cancel() }

    /// The first line of every request.
    var heard: [String] { queue.sync { requests } }

    private func join(_ c: NWConnection) {
        open.append(c)
        c.start(queue: queue)
        listen(c, Data())
    }

    private func listen(_ c: NWConnection, _ before: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, end, error in
            guard let self, let data, error == nil else { return }
            let all = before + data
            guard let q = Self.question(all) else { return end ? () : listen(c, all) }
            requests.append(q.line)
            Task { [answer] in
                guard let a = await answer(q) else { return }
                c.send(content: a, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
        }
    }

    /// `nil` until all of it has come.
    private static func question(_ all: Data) -> Question? {
        guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: all[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let headers = head.dropFirst().compactMap { l in l.firstIndex(of: ":").map { (l[..<$0].lowercased(), l[$0...].dropFirst().trimmingCharacters(in: .whitespaces)) } }
        let q = Question(line: head[0], headers: Dictionary(headers) { a, _ in a }, body: Data(all[end.upperBound...]))
        return q.body.count >= Int(q.headers["content-length"] ?? "") ?? 0 ? q : nil
    }
}
