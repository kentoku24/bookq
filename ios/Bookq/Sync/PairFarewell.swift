import Foundation

/// Gives a seat back when the line it was used on is gone: another line
/// takes the seat with RESUME and leaves it with LEAVE. Without it the other
/// device would wait for this one until the server lets the seat go.
@MainActor
struct PairFarewell {
    let seat: PairStore.Member
    let url: URL
    /// The sign-in of the moment the pair was left; the app may have signed
    /// out since.
    let token: String?
    let transportFactory: () -> PairTransporting
    let clock: PairClock
    /// The server has let the seat go by then.
    let until: TimeInterval

    func say() async {
        var pause: TimeInterval = 1
        while clock.now() < until {
            if await attempt() { return }
            guard (try? await clock.sleep(min(pause, until - clock.now()))) != nil else { return }
            pause = min(pause * 2, 5)
        }
    }

    /// One line. False when another try is worth it.
    private func attempt() async -> Bool {
        let line = transportFactory()
        let events = await line.connect(url: url, token: token)
        let patience = Task { [clock] in
            guard (try? await clock.sleep(10)) != nil else { return }
            await line.closeSocket()
        }
        // What did not get out has not been heard.
        let isOver = (try? await converse(on: line, events)) ?? false
        patience.cancel()
        await line.closeSocket()
        return isOver
    }

    private func converse(on line: PairTransporting,
                          _ events: AsyncStream<PairSocket.Event>) async throws -> Bool {
        for await event in events {
            guard case .frame(let text) = event else {
                if case .open = event { continue }
                return false
            }
            let frame = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            switch frame?["type"] as? String {
            case "HELLO":
                let resume = PairStore.wireRequest(
                    "RESUME", payload: PairStore.resumePayload(seat), sessionId: seat.sessionId)
                try await line.send(resume.text)
            case "ACK":
                let leave = PairStore.wireRequest("LEAVE", payload: [:], sessionId: seat.sessionId)
                try await line.send(leave.text)
                return true
            case "REJECT":
                // The server may not have noticed yet that the old line is
                // gone; any other reason means there is no seat left.
                return frame?["reason"] as? String != "resume_in_use"
            default:
                continue
            }
        }
        return false
    }
}
