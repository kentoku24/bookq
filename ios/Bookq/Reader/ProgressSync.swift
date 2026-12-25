import BookqCore
import Foundation

/// Server transport for the reading positions — carries the store's
/// unsent records (one per folder) and pulls the server's list (one per
/// folder). Swift port of `web/static/progress/sync.js`. Same wire
/// ({folder,page,total,ts}), same policy: 2s trailing debounce, one
/// in-flight PUT, dedup by "folder|page|total", backoff 4s→8s→…→60s on
/// network/5xx/408/429, original-ts preserved on requeue.
///
/// Store-backed mode (after `ReadingProgressStore.attach`): every entry
/// with `unsent == true` is sent, oldest `ts` first, one PUT each; a
/// successful PUT marks only the record whose `ts` still matches as sent.
/// A refusal (4xx other than 401/403/408/429) leaves the record unsent and
/// marks its `ts` refused until the next `syncWithServer()`; 401/403
/// blocks every PUT until a new `ProgressSync` is attached (re-login or
/// relaunch). A standalone instance (no store) keeps the old single-record
/// queue for direct `push`/`flush` callers.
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
    /// Test hook — override to avoid real sleeps (or to stop retries while
    /// offline).
    var sleep: (Double) async -> Void = { secs in
        try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
    }

    /// The store this transport carries for (`ReadingProgressStore.attach`).
    weak var store: ReadingProgressStore?

    // Standalone (no store) queue.
    private var pending: Record?
    private var inFlight = false
    private var sendTask: Task<Void, Never>?
    private var lastSentKey: String?

    // Store-backed sending.
    private var drainTask: Task<Void, Never>?
    /// Folders whose record at this ts the server refused (C6). Cleared by
    /// the next `syncNow()` (boot / foreground / online recovery).
    private var refused: ServerPathMap<Int> = [:]
    /// Set by 401/403: no PUT until this transport is replaced.
    private var blocked = false

    private var timer: Task<Void, Never>?
    private var retryDelay: Double = 0
    private var epoch = 0

    init(api: BookqAPI) { self.api = api }

    /// Dedup identity. The folder goes in as `ServerPath.key` so NFC and
    /// NFD spellings of a folder (two folders on the server) never count
    /// as the same position.
    private func key(_ r: Record) -> String { "\(ServerPath.key(r.folder))|\(r.page)|\(r.total)" }

    /// 408/429 transient; every other 4xx is a definitive rejection.
    static func droppable(_ status: Int) -> Bool {
        status >= 400 && status < 500 && status != 408 && status != 429
    }

    /// A record the server looked at and will not have. 401/403 are about
    /// who sends, 408/429 about when (`Sync.isRefusal`).
    static func isRefusal(_ status: Int) -> Bool {
        (400..<500).contains(status) && ![401, 403, 408, 429].contains(status)
    }

    /// Queue a trailing-edge PUT (2s debounce). Never blocks the turn path.
    func push(_ rec: Record) {
        guard store != nil else {
            legacyPush(rec)
            return
        }
        guard !blocked else { return }
        // A drain already under way picks up whatever is unsent now; a
        // retry timer is already armed during backoff.
        if drainTask != nil { return }
        if retryDelay > 0, timer != nil { return }
        armTimer(2)
    }

    /// Send the queued records now (hide/foreground transitions).
    func flush() {
        guard store != nil else {
            legacySendNow()
            return
        }
        guard !blocked, drainTask == nil else { return }
        timer?.cancel(); timer = nil
        _ = startDrain()
    }

    private func armTimer(_ secs: Double) {
        timer?.cancel()
        let s = secs
        timer = Task { [weak self] in
            await self?.sleep(s)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.timerFired() }
        }
    }

    private func timerFired() {
        guard !Task.isCancelled else { return }
        timer = nil
        if store != nil {
            guard !blocked, drainTask == nil else { return }
            _ = startDrain()
        } else {
            legacySendNow()
        }
    }

    // MARK: - Store-backed sending

    /// The next record to send: unsent, not refused at this `ts`, oldest
    /// first.
    private func nextSendable(in store: ReadingProgressStore) -> Record? {
        store.entries
            .compactMap { path, entry -> Record? in
                guard entry.unsent == true, refused[path] != entry.ts else { return nil }
                return Record(folder: path, page: entry.page, total: entry.total, ts: entry.ts)
            }
            .sorted { a, b in
                a.ts != b.ts ? a.ts < b.ts : a.folder < b.folder
            }
            .first
    }

    @discardableResult
    private func startDrain() -> Task<Void, Never>? {
        guard store != nil, !blocked else { return nil }
        if let drainTask { return drainTask }
        let gen = epoch
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drain(gen)
        }
        drainTask = task
        return task
    }

    private func drain(_ gen: Int) async {
        defer {
            if gen == epoch { drainTask = nil }
        }
        while gen == epoch, !blocked {
            guard let store, let rec = nextSendable(in: store) else { break }
            do {
                _ = try await api.putReadingPosition(ReadingPosition(
                    folder: rec.folder, page: rec.page, total: rec.total, ts: rec.ts))
                guard gen == epoch else { return }
                // Only the record whose ts still matches is marked sent: a
                // page turned while this PUT was out stays unsent (C5).
                store.markSent(folder: rec.folder, ts: rec.ts)
                retryDelay = 0
            } catch APIError.unauthorized(let s) where s == 401 || s == 403 {
                guard gen == epoch else { return }
                // Every record stays unsent and no PUT goes out until a new
                // transport is attached (re-login / relaunch) (C7).
                blocked = true
                timer?.cancel(); timer = nil
                return
            } catch APIError.status(let s) where Self.isRefusal(s) {
                guard gen == epoch else { return }
                // Leave it unsent; don't retry this ts until the next
                // syncWithServer(), but keep sending everything else (C6).
                refused[rec.folder] = rec.ts
                continue
            } catch APIError.unauthorized(let s) where Self.isRefusal(s) {
                guard gen == epoch else { return }
                refused[rec.folder] = rec.ts
                continue
            } catch {
                guard gen == epoch else { return }
                if Task.isCancelled { return }
                retryDelay = min((retryDelay == 0 ? 2 : retryDelay) * 2, 60)
                armTimer(retryDelay)
                return
            }
        }
        if gen == epoch { retryDelay = 0 }
    }

    /// The explicit sync pass (boot / foreground / online recovery):
    /// refused records are tried once more, and everything unsent is sent
    /// now. Returns once the attempt has finished.
    func syncNow() async {
        guard store != nil else {
            legacySendNow()
            return
        }
        guard !blocked else { return }
        refused = [:]
        timer?.cancel(); timer = nil
        retryDelay = 0
        if let drainTask {
            await drainTask.value
        }
        guard !blocked, store != nil else { return }
        // A drain that ended on a transient failure armed its backoff — the
        // explicit sync already had its attempt.
        if timer != nil { return }
        let task = startDrain()
        await task?.value
    }

    // MARK: - Standalone (legacy) queue

    private func legacyPush(_ rec: Record) {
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

    private func legacySendNow() {
        timer?.cancel(); timer = nil
        guard let rec = pending, !inFlight else { return }
        if key(rec) == lastSentKey { pending = nil; return }
        pending = nil
        inFlight = true
        let gen = epoch
        sendTask = Task {
            let outcome: String
            do {
                _ = try await api.putReadingPosition(ReadingPosition(
                    folder: rec.folder, page: rec.page, total: rec.total, ts: rec.ts))
                lastSentKey = key(rec)
                outcome = "sent"
            } catch APIError.status(let s) where Self.droppable(s) {
                outcome = "dropped"
            } catch APIError.unauthorized(let s) where Self.droppable(s) {
                // BookqAPI reports 401/403 as `.unauthorized`, not
                // `.status` — after its one token refresh has already
                // failed. Retrying cannot succeed until the user signs in
                // again (and the next account must not inherit this
                // record), so it drops like every other definitive 4xx
                // instead of backing off forever.
                outcome = "dropped"
            } catch {
                outcome = "retry"
            }
            guard gen == epoch else { return }
            inFlight = false
            if outcome != "retry" {
                retryDelay = 0
                if pending != nil { legacySendNow() }
            } else {
                if pending == nil { pending = rec }
                retryDelay = min((retryDelay == 0 ? 2 : retryDelay) * 2, 60)
                armTimer(retryDelay)
            }
        }
    }

    // MARK: - Wire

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
    /// server. `ReadingProgressStore.attach` calls this on the outgoing
    /// sync — the api client reads the shared token box per request, so
    /// an account-A debounce/in-flight PUT surviving the switch would
    /// land under account B's credentials and write A's position into
    /// B's server slot. `epoch` bump also voids the in-flight
    /// completion's bookkeeping; `sendTask?.cancel()` aborts the
    /// URLSession request while it is still on the client.
    func reset() {
        pending = nil
        lastSentKey = nil
        retryDelay = 0
        refused = [:]
        blocked = false
        epoch += 1
        inFlight = false
        timer?.cancel(); timer = nil
        sendTask?.cancel(); sendTask = nil
        drainTask?.cancel(); drainTask = nil
    }

    /// DELETE the record and drop everything that could write back.
    func remove() async -> Bool {
        pending = nil
        lastSentKey = nil
        retryDelay = 0
        refused = [:]
        epoch += 1
        inFlight = false
        timer?.cancel(); timer = nil
        sendTask?.cancel(); sendTask = nil
        drainTask?.cancel(); drainTask = nil
        do {
            try await api.deleteReadingPosition()
            return true
        } catch {
            return false
        }
    }
}
