import BookqCore
import Foundation
import Testing
@testable import Bookq

/// The server's end of every line that a `PairStore` opens. It says what it is
/// told, and keeps what it hears.
@MainActor
final class Exchange {
    private(set) var lines: [Line] = []
    private var taken: [String: Int] = [:]
    /// The book that is open: pages 1 and 2, and page 3 with nothing beside it.
    var table = Exchange.table([("作品A/第1話", ["p1.png", "p2.png", "p3.png"])])

    func open() -> any PairTransporting {
        lines.append(Line())
        return lines.last!
    }

    func say(_ frame: [String: Any]) async {
        var f = frame
        f["v"] = f["v"] ?? 1
        await lines.last!.say(String(decoding: try! JSONSerialization.data(withJSONObject: f), as: UTF8.self))
    }

    /// Everything of this kind that was said on any line.
    func heard(_ type: String) async -> [[String: Any]] {
        var all: [[String: Any]] = []
        for l in lines {
            all += await l.heard.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        return all.filter { $0["type"] as? String == type }
    }

    /// The next one of this kind, once it has been said.
    func next(_ type: String) async throws -> [String: Any] {
        let n = taken[type, default: 0]
        guard await until(within: 10, { await self.heard(type).count > n }) else { throw URLError(.timedOut) }
        taken[type] = n + 1
        return await heard(type)[n]
    }

    /// Everything said so far has been heard, and answered if it is going to be.
    func isSettled() async throws {
        await say(["type": "PING", "seq": 1])
        _ = try await next("PONG")
    }

    /// As many lines as that have been opened.
    func opened(_ n: Int) async -> Bool { await until(within: 10) { self.lines.count >= n } }

    actor Line: PairTransporting {
        private(set) var heard: [String] = []
        private(set) var isClosed = false
        private(set) var token: String?
        private var frames: AsyncStream<String>.Continuation?
        private var early: [String] = []

        func connect(url: URL, token: String?) -> AsyncStream<String> {
            let (stream, frames) = AsyncStream.makeStream(of: String.self)
            self.token = token
            self.frames = frames
            for t in early { frames.yield(t) }
            return stream
        }

        func send(_ text: String) { if !isClosed { heard.append(text) } }

        func close() {
            isClosed = true
            frames?.finish()
        }

        func say(_ text: String) {
            if let frames { frames.yield(text) } else { early.append(text) }
        }

        /// It breaks.
        func cut() { frames?.finish() }
    }
}

/// What the server says when all is well.
extension Exchange {
    /// Two pages to a spread, the first one on the right.
    static func table(_ chapters: [(folder: String, pages: [String])]) -> [String: Any] {
        var spreads: [[String: Any]] = [], all: [[String: Any]] = []
        var parts: [[String: Any]] = []
        for c in chapters {
            let pages = c.pages.map { ["folder": c.folder, "name": $0] }
            for i in stride(from: 0, to: pages.count, by: 2) {
                spreads.append(["id": "s\(spreads.count)", "chapterFolder": c.folder, "right": pages[i],
                                "left": i + 1 < pages.count ? pages[i + 1] as Any : NSNull()])
            }
            parts.append(["name": c.folder, "folder": c.folder, "pages": pages])
            all += pages
        }
        var m: [String: Any] = ["v": 1, "folder": chapters[0].folder, "offset": 1, "initial": ["spreadId": "s0"],
                                "pageRefs": all, "chapters": parts, "spreadTable": spreads]
        m["digest"] = CanonicalJSON.manifestDigest(m)
        return m
    }

    func accept(_ request: [String: Any], _ data: [String: Any] = [:]) async {
        await say(["type": "ACK", "requestId": request["requestId"]!, "request": request["type"]!, "data": data])
    }

    func refuse(_ request: [String: Any], _ reason: String, _ snapshot: [String: Any]? = nil) async {
        var f: [String: Any] = ["type": "REJECT", "requestId": request["requestId"]!, "request": request["type"]!, "reason": reason]
        f["snapshot"] = snapshot
        await say(f)
    }

    static func place(_ role: PairRole = .leader) -> [String: Any] {
        ["sessionId": "s1", "memberId": role == .leader ? "m1" : "m2", "role": role.rawValue, "resumeToken": "key"]
    }

    static func state(_ revision: Int, _ phase: String, epoch: Int = 1, version: Int = 1, spread: String? = "s0",
                      side: PairSide = .right, offset: Int = 1) -> [String: Any] {
        var f: [String: Any] = [
            "type": "STATE", "sessionId": "s1", "revision": revision, "workEpoch": epoch, "manifestVersion": version,
            "phase": phase, "offset": offset, "leaderSide": side.rawValue,
            "presence": ["m1": ["role": "leader", "status": "active", "name": "iPhone", "ready": true],
                         "m2": ["role": "follower", "status": "active", "name": "iPad", "ready": true]],
        ]
        f["spreadId"] = spread
        return f
    }

    /// The table in two pieces.
    func sendTable(epoch: Int = 1, version: Int = 1, digest: String? = nil) async {
        let text = String(decoding: try! JSONSerialization.data(withJSONObject: table), as: UTF8.self)
        let half = text.index(text.startIndex, offsetBy: text.count / 2)
        for (i, part) in [text[..<half], text[half...]].enumerated() {
            await say(["type": "MANIFEST", "kind": "manifest-chunk", "sessionId": "s1", "workEpoch": epoch,
                       "manifestVersion": version, "digest": digest ?? table["digest"]!,
                       "index": i, "count": 2, "data": String(part)])
        }
    }

    /// The line is taken up again.
    func resume(_ role: PairRole = .leader) async throws {
        #expect(await until(within: 10) { self.taken["RESUME", default: 0] + 2 <= self.lines.count })
        await say(["type": "HELLO"])
        await accept(try await next("RESUME"), Self.place(role))
    }

    /// In a pair, with nothing open.
    func pair(_ s: PairStore, as role: PairRole = .leader) async throws {
        let entry = Task { role == .leader ? try await s.create() : try await s.join(code: "123456") }
        #expect(await opened(1))
        await say(["type": "HELLO"])
        await accept(try await next(role == .leader ? "CREATE" : "JOIN"), Self.place(role))
        try await entry.value
        await say(Self.state(1, "selecting", epoch: 0, version: 0, spread: nil))
        #expect(await until(within: 5) { s.phase == .selecting })
    }

    /// In a pair, with a book open at its first spread.
    func read(_ s: PairStore, as role: PairRole = .leader) async throws {
        try await pair(s, as: role)
        await sendTable()
        let ready = try await next("READY")
        #expect(ready["workEpoch"] as? Int == 1)
        #expect((ready["payload"] as? [String: Any])?["manifestVersion"] as? Int == 1)
        await say(Self.state(5, "reading"))
        #expect(await until(within: 5) { s.projection != nil })
    }
}
