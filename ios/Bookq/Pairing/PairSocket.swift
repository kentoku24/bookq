import Foundation

/// A line to the server, as far as `PairStore` is concerned.
protocol PairTransporting: Actor {
    /// Ends with the line.
    func connect(url: URL, token: String?) -> AsyncStream<String>
    func send(_ text: String) async throws
    func close()
}

/// `/ws/reader-sync`, one JSON text a frame. Used once.
actor PairSocket: PairTransporting {
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var frames: AsyncStream<String>.Continuation?

    func connect(url: URL, token: String?) -> AsyncStream<String> {
        var r = URLRequest(url: url)
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let session = URLSession(configuration: .ephemeral), task = session.webSocketTask(with: r)
        self.session = session
        self.task = task
        let (stream, frames) = AsyncStream.makeStream(of: String.self)
        self.frames = frames
        task.resume()
        Task {
            while let m = try? await task.receive() {
                switch m {
                case .string(let text): frames.yield(text)
                case .data(let data): frames.yield(String(decoding: data, as: UTF8.self))
                @unknown default: break
                }
            }
            frames.finish()
        }
        return stream
    }

    func send(_ text: String) async throws { try await task?.send(.string(text)) }

    func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        session?.finishTasksAndInvalidate()
        frames?.finish()
    }
}
