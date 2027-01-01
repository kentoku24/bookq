import BookqCore
import Foundation

/// Server transport for the reading positions — sends what the store holds
/// unsent, one record per folder, and pulls the server's list. Same wire
/// ({folder,page,total,ts}) and pace as `web/static/progress/sync.js`: 2s
/// trailing debounce, one in-flight PUT, backoff 4s→8s→…→60s on
/// network/5xx/408/429, original ts on every try. The records themselves
/// stay in `ReadingProgressStore` until the server has taken them, so
/// nothing that goes wrong here loses one.
@MainActor
final class ProgressSync {
    struct Record: Equatable, Codable {
        var folder: String
        var page: Int
        var total: Int
        var ts: Int            // client ms
    }

    private let api: BookqAPI
    var nowMs: () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }
    /// Test hook — override to avoid real sleeps.
    var sleep: (Double) async -> Void = { secs in
        try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
    }

    /// The record pushed last: all there is to send while no store is
    /// attached.
    private var pending: Record?
    /// The attached store's records the server has not taken yet.
    var unsent: (() -> [Record])?
    /// The server has this record now, or a newer one for its folder.
    var onAccepted: ((Record) -> Void)?
    /// What the server turned down (`droppable`): folder → ts. The same
    /// record would be turned down again, so it waits for `sendAll`.
    private var refused: ServerPathMap<Int> = [:]
    /// The server turned the account down: nothing goes out until the next
    /// sign-in, which brings a new `ProgressSync`.
    private var unauthorized = false
    private var inFlight = false
    /// A record is on its way to the server.
    var isSending: Bool { inFlight }
    private var timer: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var lastSentKey: String?
    private var retryDelay: Double = 0
    private var epoch = 0

    init(api: BookqAPI) { self.api = api }

    /// Dedup identity. The folder goes in as `ServerPath.key` so NFC and
    /// NFD spellings of a folder (two folders on the server) never count
    /// as the same position.
    private func key(_ r: Record) -> String { "\(ServerPath.key(r.folder))|\(r.page)|\(r.total)" }

    /// 408/429 transient; every other 4xx is a definitive rejection, not
    /// tried again on the backoff.
    static func droppable(_ status: Int) -> Bool {
        status >= 400 && status < 500 && status != 408 && status != 429
    }

    /// Queue a trailing-edge PUT (2s debounce). Never blocks the turn path.
    func push(_ rec: Record) {
        if var p = pending, key(p) == key(rec) {
            if rec.ts < p.ts { p.ts = rec.ts; pending = p }
        } else {
            pending = rec
        }
        // During backoff a timer is already armed — re-arming to 2s would
        // defeat the backoff while the user keeps turning pages offline.
        if retryDelay > 0 && (timer != nil || inFlight) { return }
        armTimer(2)
    }

    /// Send now instead of after the debounce (hide/foreground
    /// transitions).
    func flush() { sendNow() }

    /// Send everything unsent now, what the server turned down before
    /// included: its clock may have reached a record from the future.
    func sendAll() {
        refused = [:]
        sendNow()
    }

    private func armTimer(_ secs: Double) {
        timer?.cancel()
        let s = secs
        timer = Task { [weak self] in
            await self?.sleep(s)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.sendNow() }
        }
    }

    /// The next record to send: the store's oldest unsent one.
    private func next() -> Record? {
        guard let unsent else {
            return pending.flatMap { key($0) == lastSentKey ? nil : $0 }
        }
        return unsent().filter { refused[$0.folder] != $0.ts }.min { $0.ts < $1.ts }
    }

    private func sendNow() {
        timer?.cancel(); timer = nil
        guard !inFlight, !unauthorized else { return }
        let next = next()
        pending = nil
        guard let rec = next else { return }
        inFlight = true
        let gen = epoch
        sendTask = Task {
            let outcome: Outcome
            do {
                _ = try await api.putReadingPosition(ReadingPosition(
                    folder: rec.folder, page: rec.page, total: rec.total, ts: rec.ts))
                outcome = .accepted
            } catch APIError.status(let s) where Self.droppable(s) {
                outcome = .refused
            } catch APIError.unauthorized(let status) {
                // BookqAPI reports 401/403 as `.unauthorized`, not
                // `.status` — after its one token refresh has already
                // failed. It is about who sends, not about this record: no
                // other one can succeed either until the user signs in
                // again. A refresh that only got no answer is like any
                // other request that did not.
                outcome = status == 401 && api.isSignedIn ? .retry : .unauthorized
            } catch {
                outcome = .retry
            }
            guard gen == epoch else { return }
            inFlight = false
            switch outcome {
            case .accepted:
                lastSentKey = key(rec)
                onAccepted?(rec)
            case .refused:
                refused[rec.folder] = rec.ts
            case .unauthorized:
                unauthorized = true
            case .retry:
                if pending == nil { pending = rec }
                retryDelay = min((retryDelay == 0 ? 2 : retryDelay) * 2, 60)
                armTimer(retryDelay)
                return
            }
            retryDelay = 0
            sendNow()
        }
    }

    private enum Outcome { case accepted, refused, unauthorized, retry }

    /// GET the stored positions, one per folder (v1 `{positions[]}`).
    /// None = server empty or fetch failed (pull-fail ≠ empty, callers use
    /// `ok`).
    func pull() async -> (ok: Bool, positions: [Record]) {
        do {
            return (true, try await api.readingPositions().map {
                Record(folder: $0.folder, page: $0.page, total: $0.total, ts: $0.ts)
            })
        } catch {
            return (false, [])
        }
    }

    /// Detach: drop every queued/in-flight send WITHOUT touching the
    /// server. `ReadingProgressStore` calls this on the outgoing sync and
    /// on an account switch — the api client reads the shared token box
    /// per request, so an account-A debounce/in-flight PUT surviving the
    /// switch would land under account B's credentials and write A's
    /// position into B's server slot. `epoch` bump also voids the
    /// in-flight completion's bookkeeping; `sendTask?.cancel()` aborts the
    /// URLSession request while it is still on the client.
    func reset() {
        pending = nil
        lastSentKey = nil
        refused = [:]
        unauthorized = false
        retryDelay = 0
        epoch += 1
        inFlight = false
        timer?.cancel(); timer = nil
        sendTask?.cancel(); sendTask = nil
    }

    /// DELETE the record and drop everything that could write back.
    func remove() async -> Bool {
        reset()
        do {
            try await api.deleteReadingPosition()
            return true
        } catch {
            return false
        }
    }
}
