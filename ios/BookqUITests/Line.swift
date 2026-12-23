import Foundation
import Network

/// The line between the app and the server, which can be cut.
///
/// Passes bytes on without looking at them. To the app it is the server, so
/// tests can take the network away in the middle of a book.
final class Line: @unchecked Sendable {
    private let queue = DispatchQueue(label: "line")
    private let listener: NWListener
    private let host: NWEndpoint.Host
    private let port: NWEndpoint.Port
    private var open: [NWConnection] = []
    private var isCut = false
    let url: String

    init(to server: String) throws {
        let c = URLComponents(string: server)!
        host = .init(c.host!)
        port = .init(rawValue: UInt16(c.port ?? 80))!
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        nonisolated(unsafe) var accept: ((NWConnection) -> Void)?
        listener.newConnectionHandler = { accept?($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let own = listener.port else { throw URLError(.cannotConnectToHost) }
        url = "http://127.0.0.1:\(own.rawValue)"
        accept = { [weak self] in self?.join($0) }
    }

    deinit { listener.cancel() }

    func cut() {
        queue.sync {
            isCut = true
            for c in open { c.cancel() }
            open = []
        }
    }

    func mend() { queue.sync { isCut = false } }

    private func join(_ app: NWConnection) {
        guard !isCut else { return app.cancel() }
        let server = NWConnection(host: host, port: port, using: .tcp)
        open += [app, server]
        app.start(queue: queue)
        server.start(queue: queue)
        pass(app, server)
        pass(server, app)
    }

    private func pass(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, end, error in
            if let data { to.send(content: data, completion: .contentProcessed { _ in }) }
            if end || error != nil {
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            } else {
                self?.pass(from, to)
            }
        }
    }
}
