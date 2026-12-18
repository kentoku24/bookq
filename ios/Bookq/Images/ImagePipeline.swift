import BookqCore
import Foundation
import os
import UIKit

// MARK: - Public value types

/// One decode: a URL at a target pixel size. Two requests that differ
/// only in target share one byte fetch but decode separately.
struct ImageRequest: Hashable, Sendable {
    enum Target: Hashable, Sendable {
        /// Pixel box; the long side comes from `DecodeMath.maxPixelSize`.
        case fit(width: Int, height: Int)
        /// Full-resolution decode (zoom).
        case original
    }

    var url: URL
    var target: Target
}

enum ImagePriority: Int, Comparable, Sendable {
    case low, normal, high

    static func < (lhs: ImagePriority, rhs: ImagePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var taskPriority: TaskPriority {
        switch self {
        case .low: return .utility
        case .normal: return .medium
        case .high: return .userInitiated
        }
    }
}

/// A decoded, display-ready bitmap. `@unchecked` because UIImage is
/// immutable once ImageIO has produced it.
struct DecodedImage: @unchecked Sendable {
    /// Already decoded (ShouldCacheImmediately), scale 1, orientation up.
    let image: UIImage
    /// The source's pixel size after EXIF orientation.
    let sourcePixelSize: CGSize

    var aspectRatio: CGFloat { sourcePixelSize.width / max(sourcePixelSize.height, 1) }

    /// The bitmap's own pixel size (≤ `sourcePixelSize`).
    var pixelSize: CGSize {
        CGSize(width: image.size.width * image.scale,
               height: image.size.height * image.scale)
    }

    /// Whether this bitmap has at least the detail `target` would decode,
    /// so a request for `target` can be served by it without a re-decode.
    /// 1 px slack absorbs ImageIO's rounding of the short side.
    func covers(_ target: ImageRequest.Target) -> Bool {
        let need: CGSize
        switch target {
        case .original:
            need = sourcePixelSize
        case .fit(let width, let height):
            need = DecodeMath.fitPixelSize(
                source: sourcePixelSize, box: CGSize(width: width, height: height))
        }
        let have = pixelSize
        return have.width + 1 >= need.width && have.height + 1 >= need.height
    }
}

enum ImagePipelineError: Error, Equatable {
    case notConfigured
    case cancelled
    case decodeFailed
    case unavailable(status: Int?)
}

// MARK: - Pipeline

/// Every remote image in the app goes through here: covers, reader pages,
/// overview thumbnails, the paired reader and the external display.
///
/// Lookup order: memory → downloaded offline file → disk byte cache →
/// network. Bytes are fetched once per URL and decoded once per
/// `ImageRequest`, at the requester's pixel size, with ImageIO on a
/// background thread — the main thread never decodes and never does file
/// I/O for an image.
///
/// The actor only does bookkeeping (job tables, waiter lists, slot
/// queues). File reads/writes, hashing and decoding run in detached
/// tasks, and the network fetch is an awaited nonisolated closure, so the
/// actor's executor is never blocked for long.
actor ImagePipeline {
    struct Configuration: Sendable {
        /// "host|email" — the same scope string the offline and progress
        /// stores use.
        var scope: String
        /// `BookqAPI.imageData` (Bearer + one 401 refresh).
        var fetch: @Sendable (URL) async throws -> Data
        /// Downloaded pages (`OfflineFileIndex.candidateFile(for:)`). May
        /// name a file that does not exist; a failed read falls through to
        /// the byte cache and the network. Must not hop to the main actor.
        var offlineFile: @Sendable (URL) async -> URL? = { _ in nil }
    }

    static let shared = ImagePipeline(
        diskRoot: defaultDiskRoot,
        memoryLimitBytes: defaultMemoryLimitBytes,
        aspectRatioFile: defaultAspectRatioFile)

    /// `Caches/BookqImages` — the shared instance's byte cache root.
    static var defaultDiskRoot: URL {
        URL.cachesDirectory.appending(path: "BookqImages", directoryHint: .isDirectory)
    }

    /// `Application Support/bookq-aspect-ratios.json`.
    static var defaultAspectRatioFile: URL {
        URL.applicationSupportDirectory.appending(
            path: "bookq-aspect-ratios.json", directoryHint: .notDirectory)
    }

    /// min(physical memory / 8, 384 MB): a screen-sized page is ~10–20 MB
    /// RGBA, so this holds the prefetch window plus the visible spread on
    /// every supported device without inviting jetsam on 4 GB phones.
    static var defaultMemoryLimitBytes: Int {
        min(Int(clamping: ProcessInfo.processInfo.physicalMemory / 8), 384 * 1024 * 1024)
    }

    /// Disk cache ceiling (all scopes); trimmed to 80% when exceeded.
    static let diskLimitBytes: Int64 = 1536 * 1024 * 1024
    static let diskTrimFraction = 0.8
    /// Check the disk size every this many cache writes.
    static let writesPerTrimCheck = 32
    static let networkConcurrency = 6
    static let decodeConcurrency = 3
    /// A byte fetch whose last waiter left survives this long before it
    /// is cancelled — a view that re-requests the same URL at a new size
    /// (cancel old task, start new one) must not restart the download.
    static let orphanGrace: Duration = .milliseconds(150)

    // MARK: State readable without an actor hop

    private struct SyncState: Sendable {
        var epoch: UInt64 = 0
        var configuration: Configuration?
    }

    /// Epoch + configuration. Behind a lock (not actor state) so that
    /// `configure`/`reset` take effect the moment they return: a request
    /// issued right after a server switch can never start under the old
    /// scope, and a stale job's result is checked against the epoch under
    /// the same lock it is cached under.
    private let sync: OSAllocatedUnfairLock<SyncState>
    private let memory: ImageMemoryCache
    private let aspectRatios: AspectRatioStore
    private let diskRoot: URL

    // MARK: Actor-isolated bookkeeping

    private final class DecodeJob {
        let id: UInt64
        let request: ImageRequest
        let epoch: UInt64
        var priority: ImagePriority
        var waiters: [UInt64: CheckedContinuation<DecodedImage, any Error>] = [:]
        /// Kept alive by the current prefetch set even with no waiters.
        var prefetchHeld = false
        var task: Task<Void, Never>?

        init(id: UInt64, request: ImageRequest, epoch: UInt64, priority: ImagePriority) {
            self.id = id
            self.request = request
            self.epoch = epoch
            self.priority = priority
        }
    }

    private final class DataJob {
        let id: UInt64
        let url: URL
        let epoch: UInt64
        /// Queue order within a priority — inherited from the decode job
        /// that created it, so prefetch fetches run nearest-first.
        let seq: UInt64
        var priority: ImagePriority
        var waiters: [UInt64: CheckedContinuation<Data, any Error>] = [:]
        var task: Task<Void, Never>?
        var graceTask: Task<Void, Never>?

        init(id: UInt64, url: URL, epoch: UInt64, seq: UInt64, priority: ImagePriority) {
            self.id = id
            self.url = url
            self.epoch = epoch
            self.seq = seq
            self.priority = priority
        }
    }

    private enum SlotKind: Sendable { case network, decode }

    private struct SlotRequest {
        let ticket: UInt64
        var priority: ImagePriority
        let seq: UInt64
        let continuation: CheckedContinuation<Void, any Error>
    }

    /// Counting semaphore with a priority-ordered wait queue (high before
    /// normal before low, FIFO by seq within a priority). A released slot
    /// is handed straight to the next waiter, so `running` only drops
    /// when nobody is queued.
    private struct SlotLimiter {
        let limit: Int
        var running = 0
        var waiting: [SlotRequest] = []

        init(limit: Int) { self.limit = limit }

        mutating func popNext() -> SlotRequest? {
            guard var best = waiting.indices.first else { return nil }
            for i in waiting.indices.dropFirst() {
                let c = waiting[i], b = waiting[best]
                if c.priority > b.priority || (c.priority == b.priority && c.seq < b.seq) {
                    best = i
                }
            }
            return waiting.remove(at: best)
        }

        mutating func raise(ticket: UInt64, to priority: ImagePriority) {
            guard let i = waiting.firstIndex(where: { $0.ticket == ticket }),
                  waiting[i].priority < priority else { return }
            waiting[i].priority = priority
        }
    }

    private var nextID: UInt64 = 0
    private var decodeJobs: [ImageRequest: DecodeJob] = [:]
    private var dataJobs: [URL: DataJob] = [:]
    private var prefetchSet: Set<ImageRequest> = []
    private var networkSlots = SlotLimiter(limit: ImagePipeline.networkConcurrency)
    private var decodeSlots = SlotLimiter(limit: ImagePipeline.decodeConcurrency)
    private var writesSinceTrimCheck = 0
    private var trimming = false

    /// Designated init — tests pass a temp `diskRoot` and nil
    /// `aspectRatioFile` (in-memory ratios).
    init(diskRoot: URL, memoryLimitBytes: Int, aspectRatioFile: URL?) {
        let memory = ImageMemoryCache(costLimit: memoryLimitBytes)
        self.memory = memory
        self.diskRoot = diskRoot
        self.aspectRatios = AspectRatioStore(fileURL: aspectRatioFile)
        self.sync = OSAllocatedUnfairLock(initialState: SyncState())
        // UIApplication is main-actor territory; the purge itself only
        // touches the thread-safe NSCache wrapper.
        Task { @MainActor [weak memory] in
            guard let memory else { return }
            _ = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil, queue: nil
            ) { [weak memory] _ in
                memory?.removeAll()
            }
        }
    }

    // MARK: - Configuration

    /// Points the pipeline at a scope (server + account). Synchronous on
    /// purpose: the epoch bump and the memory purge are complete when this
    /// returns, so callers (AppModel on the main actor) need no ordering
    /// dance against views that start loading right after. Jobs from the
    /// previous epoch are cancelled asynchronously; their waiters get
    /// `.cancelled` and their results are never written to any cache.
    nonisolated func configure(_ configuration: Configuration) {
        sync.withLock { s in
            s.epoch &+= 1
            s.configuration = configuration
        }
        memory.removeAll()
        Task {
            await self.abortStaleJobs()
            await self.trimDiskIfNeeded()
        }
    }

    /// Logout: like `configure` but leaves the pipeline unconfigured —
    /// `image(_:)` throws `.notConfigured` until the next `configure`.
    /// The disk cache stays (it is per scope; the same account signing in
    /// again reuses it).
    nonisolated func reset() {
        sync.withLock { s in
            s.epoch &+= 1
            s.configuration = nil
        }
        memory.removeAll()
        Task { await self.abortStaleJobs() }
    }

    // MARK: - Synchronous reads

    /// Memory-only lookup, safe on the main thread. Returns the exact
    /// decode, or any cached decode of the same URL with at least the
    /// requested detail (a larger box or the original).
    nonisolated func cached(_ request: ImageRequest) -> DecodedImage? {
        memory.covering(request)
    }

    /// The most detailed cached decode of `url` at any size — a stand-in
    /// while the right size is decoded, or before a view knows its size.
    nonisolated func cachedAnySize(for url: URL) -> DecodedImage? {
        memory.largest(for: url)
    }

    /// Aspect ratio (w/h) recorded from any earlier header read of this
    /// page (`/view` and `/image` share an entry).
    nonisolated func aspectRatio(for url: URL) -> CGFloat? {
        aspectRatios.ratio(for: url).map { CGFloat($0) }
    }

    /// Records a page's pixel size learned without decoding it (the
    /// server's `/api/v1/images` `sizes`), so layout knows the page's shape
    /// before its bytes arrive.
    nonisolated func recordPixelSize(_ size: CGSize, for url: URL) {
        aspectRatios.record(pixelSize: size, for: url)
    }

    nonisolated func clearMemory() {
        memory.removeAll()
    }

    // MARK: - Loading

    /// Decoded image for `request`. Concurrent callers for the same
    /// request share one decode; callers for the same URL share one byte
    /// fetch. Cancelling the calling task returns `.cancelled` at once;
    /// the underlying work is cancelled only when no other caller (and no
    /// prefetch) still wants it.
    func image(_ request: ImageRequest,
               priority: ImagePriority = .high) async throws -> DecodedImage {
        if let hit = cached(request) { return hit }
        if Task.isCancelled { throw ImagePipelineError.cancelled }
        let (epoch, configured) = sync.withLock { ($0.epoch, $0.configuration != nil) }
        guard configured else { throw ImagePipelineError.notConfigured }
        let job = decodeJob(for: request, priority: priority, epoch: epoch)
        let jobID = job.id
        let waiterID = makeID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<DecodedImage, any Error>) in
                // The body runs on this actor before the first suspension,
                // so the job cannot have settled yet; the check only keeps
                // a waiter from being stranded if that ever changes.
                guard decodeJobs[request]?.id == jobID else {
                    if let hit = cached(request) {
                        continuation.resume(returning: hit)
                    } else {
                        continuation.resume(throwing: ImagePipelineError.cancelled)
                    }
                    return
                }
                job.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelDecodeWaiter(request: request, jobID: jobID, waiterID: waiterID) }
        }
    }

    /// Replaces the prefetch set. New requests start at low priority;
    /// requests that left the set are released — and cancelled if nobody
    /// is awaiting them. Requests already in memory are skipped.
    func prefetch(_ requests: [ImageRequest]) {
        let (epoch, configured) = sync.withLock { ($0.epoch, $0.configuration != nil) }
        let wanted = configured ? Set(requests) : []
        for old in prefetchSet where !wanted.contains(old) {
            guard let job = decodeJobs[old], job.prefetchHeld else { continue }
            job.prefetchHeld = false
            if job.waiters.isEmpty { abortDecodeJob(job) }
        }
        prefetchSet = wanted
        guard configured else { return }
        // Creation order = queue order within `.low`, so the caller's
        // nearest-first ordering is preserved.
        for request in requests where cached(request) == nil {
            decodeJob(for: request, priority: .low, epoch: epoch).prefetchHeld = true
        }
    }

    // MARK: - Disk cache maintenance

    /// Bytes on disk for every scope.
    func diskUsageBytes() async -> Int64 {
        let root = diskRoot
        return await Task.detached(priority: .utility) {
            ImageDiskCache.totalSize(root: root)
        }.value
    }

    /// Deletes the byte cache of every scope (memory is separate — see
    /// `clearMemory`).
    func clearDiskCache() async {
        let root = diskRoot
        writesSinceTrimCheck = 0
        await Task.detached(priority: .utility) {
            ImageDiskCache.removeAll(root: root)
        }.value
    }

    // MARK: - Decode jobs

    private func makeID() -> UInt64 {
        nextID &+= 1
        return nextID
    }

    private var currentEpoch: UInt64 { sync.withLock { $0.epoch } }

    /// The live decode job for `request`, created if needed. A job left
    /// over from an older epoch is aborted, never joined.
    @discardableResult
    private func decodeJob(for request: ImageRequest, priority: ImagePriority,
                           epoch: UInt64) -> DecodeJob {
        if let existing = decodeJobs[request] {
            if existing.epoch == epoch {
                raise(existing, to: priority)
                return existing
            }
            abortDecodeJob(existing)
        }
        let id = makeID()
        let job = DecodeJob(id: id, request: request, epoch: epoch, priority: priority)
        decodeJobs[request] = job
        job.task = Task(priority: priority.taskPriority) {
            await self.runDecodeJob(id: id, request: request, epoch: epoch)
        }
        return job
    }

    private func raise(_ job: DecodeJob, to priority: ImagePriority) {
        guard priority > job.priority else { return }
        job.priority = priority
        decodeSlots.raise(ticket: job.id, to: priority)
        if let data = dataJobs[job.request.url], data.epoch == job.epoch,
           priority > data.priority {
            data.priority = priority
            networkSlots.raise(ticket: data.id, to: priority)
        }
    }

    /// (priority, seq) of a live decode job; `.low` once it is gone.
    private func order(ofDecodeJob id: UInt64, _ request: ImageRequest) -> (ImagePriority, UInt64) {
        if let job = decodeJobs[request], job.id == id { return (job.priority, id) }
        return (.low, id)
    }

    private func runDecodeJob(id: UInt64, request: ImageRequest, epoch: UInt64) async {
        let result: Result<DecodedImage, any Error>
        do {
            let data = try await bytes(for: request, decodeJobID: id, epoch: epoch)
            let (priority, seq) = order(ofDecodeJob: id, request)
            try await acquireSlot(.decode, ticket: id, priority: priority, seq: seq)
            let decoded: DecodedImage
            do {
                decoded = try await Self.decodeDetached(
                    data, request: request, priority: priority, ratios: aspectRatios)
            } catch {
                releaseSlot(.decode)
                throw error
            }
            releaseSlot(.decode)
            result = .success(decoded)
        } catch {
            result = .failure(error)
        }
        finishDecodeJob(id: id, request: request, epoch: epoch, result: result)
    }

    private static func decodeDetached(_ data: Data, request: ImageRequest,
                                       priority: ImagePriority,
                                       ratios: AspectRatioStore) async throws -> DecodedImage {
        try await Task.detached(priority: priority.taskPriority) {
            try ImageDecoder.decode(data, target: request.target) { size in
                ratios.record(pixelSize: size, for: request.url)
            }
        }.value
    }

    private func finishDecodeJob(id: UInt64, request: ImageRequest, epoch: UInt64,
                                 result: Result<DecodedImage, any Error>) {
        var job: DecodeJob?
        if let live = decodeJobs[request], live.id == id {
            job = live
            decodeJobs[request] = nil
        }
        let waiters = job?.waiters ?? [:]
        job?.waiters = [:]
        switch result {
        case .success(let image):
            // Even an orphaned job (its waiters cancelled) keeps the
            // bitmap when the epoch still matches — the work is done.
            let stored = storeInMemory(image, for: request, epoch: epoch)
            for continuation in waiters.values {
                if stored {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: ImagePipelineError.cancelled)
                }
            }
        case .failure(let error):
            // Failures are never cached: the next request tries again.
            let mapped = Self.map(error)
            for continuation in waiters.values { continuation.resume(throwing: mapped) }
        }
    }

    /// Inserts under the epoch lock: a `configure`/`reset` racing this
    /// call either happens first (epoch mismatch → not stored) or after
    /// (its memory purge removes the entry).
    private func storeInMemory(_ image: DecodedImage, for request: ImageRequest,
                               epoch: UInt64) -> Bool {
        let memory = self.memory
        return sync.withLock { s -> Bool in
            guard s.epoch == epoch else { return false }
            memory.insert(image, for: request)
            return true
        }
    }

    private func cancelDecodeWaiter(request: ImageRequest, jobID: UInt64,
                                    waiterID: UInt64) async {
        guard let job = decodeJobs[request], job.id == jobID,
              let continuation = job.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: ImagePipelineError.cancelled)
        if job.waiters.isEmpty && !job.prefetchHeld { abortDecodeJob(job) }
    }

    private func abortDecodeJob(_ job: DecodeJob) {
        if decodeJobs[job.request]?.id == job.id { decodeJobs[job.request] = nil }
        job.task?.cancel()
        let waiters = job.waiters
        job.waiters = [:]
        for continuation in waiters.values {
            continuation.resume(throwing: ImagePipelineError.cancelled)
        }
    }

    // MARK: - Byte jobs

    /// Waits for the URL's bytes as one waiter of its (shared) data job.
    private func bytes(for request: ImageRequest, decodeJobID: UInt64,
                       epoch: UInt64) async throws -> Data {
        if Task.isCancelled { throw CancellationError() }
        let (priority, seq) = order(ofDecodeJob: decodeJobID, request)
        guard let job = dataJob(for: request.url, priority: priority, seq: seq, epoch: epoch)
        else { throw ImagePipelineError.cancelled }
        let url = request.url
        let jobID = job.id
        let waiterID = makeID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Data, any Error>) in
                guard dataJobs[url]?.id == jobID else {
                    continuation.resume(throwing: ImagePipelineError.cancelled)
                    return
                }
                job.waiters[waiterID] = continuation
                // A waiter is back — an armed orphan cancellation must not fire.
                job.graceTask?.cancel()
                job.graceTask = nil
            }
        } onCancel: {
            Task { await self.cancelDataWaiter(url: url, jobID: jobID, waiterID: waiterID) }
        }
    }

    /// The live data job for `url`, created if needed; nil when `epoch`
    /// is no longer current (the caller's work is stale).
    private func dataJob(for url: URL, priority: ImagePriority, seq: UInt64,
                         epoch: UInt64) -> DataJob? {
        let configuration = sync.withLock { s -> Configuration? in
            s.epoch == epoch ? s.configuration : nil
        }
        guard let configuration else { return nil }
        if let existing = dataJobs[url] {
            if existing.epoch == epoch {
                if priority > existing.priority {
                    existing.priority = priority
                    networkSlots.raise(ticket: existing.id, to: priority)
                }
                return existing
            }
            abortDataJob(existing)
        }
        let id = makeID()
        let job = DataJob(id: id, url: url, epoch: epoch, seq: seq, priority: priority)
        dataJobs[url] = job
        job.task = Task(priority: priority.taskPriority) {
            await self.runDataJob(id: id, url: url, epoch: epoch, configuration: configuration)
        }
        return job
    }

    private func runDataJob(id: UInt64, url: URL, epoch: UInt64,
                            configuration: Configuration) async {
        let result: Result<Data, any Error>
        do {
            result = .success(try await loadBytes(
                jobID: id, url: url, epoch: epoch, configuration: configuration))
        } catch {
            result = .failure(error)
        }
        finishDataJob(id: id, url: url, epoch: epoch, result: result)
    }

    /// Offline file → disk cache → network (bounded by the network slots).
    private func loadBytes(jobID: UInt64, url: URL, epoch: UInt64,
                           configuration: Configuration) async throws -> Data {
        // 1. A downloaded page — the SW cache-first equivalent. Never
        //    copied into the byte cache: it already lives on disk.
        if let local = await configuration.offlineFile(url),
           let data = await Self.readFileDetached(local) {
            return data
        }
        try Task.checkCancellation()
        // 2. Byte cache of this scope.
        let root = diskRoot
        let scope = configuration.scope
        if let data = await Task.detached(priority: .userInitiated, operation: {
            ImageDiskCache(root: root, scope: scope).read(url)
        }).value {
            return data
        }
        try Task.checkCancellation()
        // 3. Network.
        let (priority, seq) = order(ofDataJob: jobID, url)
        try await acquireSlot(.network, ticket: jobID, priority: priority, seq: seq)
        let fetched: Data
        do {
            fetched = try await configuration.fetch(url)
        } catch {
            releaseSlot(.network)
            throw error
        }
        releaseSlot(.network)
        persist(fetched, for: url, scope: scope, epoch: epoch)
        return fetched
    }

    private func order(ofDataJob id: UInt64, _ url: URL) -> (ImagePriority, UInt64) {
        if let job = dataJobs[url], job.id == id { return (job.priority, job.seq) }
        return (.low, id)
    }

    private static func readFileDetached(_ file: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  !data.isEmpty else { return nil }
            return data
        }.value
    }

    /// Fire-and-forget atomic write of freshly fetched bytes. Skipped when
    /// the epoch moved on (logout / server switch) or the bytes are not an
    /// image — failures are never stored.
    private func persist(_ data: Data, for url: URL, scope: String, epoch: UInt64) {
        let root = diskRoot
        let sync = self.sync
        writesSinceTrimCheck += 1
        let checkTrim = writesSinceTrimCheck >= Self.writesPerTrimCheck
        if checkTrim { writesSinceTrimCheck = 0 }
        Task.detached(priority: .utility) {
            guard ImageDecoder.looksLikeImage(data),
                  sync.withLock({ $0.epoch }) == epoch else { return }
            ImageDiskCache(root: root, scope: scope).write(data, for: url)
            if checkTrim { await self.trimDiskIfNeeded() }
        }
    }

    private func finishDataJob(id: UInt64, url: URL, epoch: UInt64,
                               result: Result<Data, any Error>) {
        guard let job = dataJobs[url], job.id == id else { return }
        dataJobs[url] = nil
        job.graceTask?.cancel()
        let waiters = job.waiters
        job.waiters = [:]
        let current = currentEpoch == epoch
        for continuation in waiters.values {
            switch result {
            case .success(let data):
                if current {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: ImagePipelineError.cancelled)
                }
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }

    private func cancelDataWaiter(url: URL, jobID: UInt64, waiterID: UInt64) async {
        guard let job = dataJobs[url], job.id == jobID,
              let continuation = job.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
        guard job.waiters.isEmpty else { return }
        job.graceTask?.cancel()
        job.graceTask = Task {
            try? await Task.sleep(for: Self.orphanGrace)
            if Task.isCancelled { return }
            await self.abortDataJobIfOrphaned(url: url, jobID: jobID)
        }
    }

    private func abortDataJobIfOrphaned(url: URL, jobID: UInt64) async {
        guard let job = dataJobs[url], job.id == jobID, job.waiters.isEmpty else { return }
        abortDataJob(job)
    }

    private func abortDataJob(_ job: DataJob) {
        if dataJobs[job.url]?.id == job.id { dataJobs[job.url] = nil }
        job.task?.cancel()
        job.graceTask?.cancel()
        let waiters = job.waiters
        job.waiters = [:]
        for continuation in waiters.values {
            continuation.resume(throwing: ImagePipelineError.cancelled)
        }
    }

    /// After `configure`/`reset`: every job of an older epoch is cancelled
    /// and its waiters released with `.cancelled`.
    private func abortStaleJobs() async {
        let epoch = currentEpoch
        for job in Array(decodeJobs.values) where job.epoch != epoch { abortDecodeJob(job) }
        for job in Array(dataJobs.values) where job.epoch != epoch { abortDataJob(job) }
    }

    // MARK: - Concurrency slots

    private func withSlots<R>(_ kind: SlotKind, _ body: (inout SlotLimiter) -> R) -> R {
        switch kind {
        case .network: return body(&networkSlots)
        case .decode: return body(&decodeSlots)
        }
    }

    /// Takes a slot, waiting in priority order when all are busy. A
    /// cancelled waiter leaves the queue and throws; a slot handed over to
    /// a task cancelled in the meantime is given straight back.
    private func acquireSlot(_ kind: SlotKind, ticket: UInt64,
                             priority: ImagePriority, seq: UInt64) async throws {
        if Task.isCancelled { throw CancellationError() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                // Free slot → take it now; otherwise queue. Deciding both
                // in one actor turn means a slot freed in between can
                // never be missed.
                let granted = withSlots(kind) { slots -> Bool in
                    if slots.running < slots.limit {
                        slots.running += 1
                        return true
                    }
                    slots.waiting.append(SlotRequest(ticket: ticket, priority: priority,
                                                     seq: seq, continuation: continuation))
                    return false
                }
                if granted { continuation.resume() }
            }
        } onCancel: {
            Task { await self.cancelSlotWait(kind, ticket: ticket) }
        }
        if Task.isCancelled {
            releaseSlot(kind)
            throw CancellationError()
        }
    }

    private func releaseSlot(_ kind: SlotKind) {
        let next = withSlots(kind) { slots -> SlotRequest? in
            if let next = slots.popNext() { return next }
            slots.running = max(slots.running - 1, 0)
            return nil
        }
        next?.continuation.resume()
    }

    private func cancelSlotWait(_ kind: SlotKind, ticket: UInt64) async {
        let removed = withSlots(kind) { slots -> SlotRequest? in
            guard let i = slots.waiting.firstIndex(where: { $0.ticket == ticket }) else {
                return nil
            }
            return slots.waiting.remove(at: i)
        }
        removed?.continuation.resume(throwing: CancellationError())
    }

    // MARK: - Disk trim

    private func trimDiskIfNeeded() async {
        guard !trimming else { return }
        trimming = true
        let root = diskRoot
        await Task.detached(priority: .utility) {
            ImageDiskCache.trim(root: root, limit: ImagePipeline.diskLimitBytes,
                                targetFraction: ImagePipeline.diskTrimFraction)
        }.value
        trimming = false
    }

    // MARK: - Errors

    private static func map(_ error: any Error) -> ImagePipelineError {
        if let own = error as? ImagePipelineError { return own }
        if error is CancellationError { return .cancelled }
        if let api = error as? APIError {
            switch api {
            case .status(let status): return .unavailable(status: status)
            case .unauthorized(let status): return .unavailable(status: status)
            case .decode, .protocolError, .staleCredentialScope, .foreignOrigin:
                return .unavailable(status: nil)
            }
        }
        if let url = error as? URLError, url.code == .cancelled { return .cancelled }
        return .unavailable(status: nil)
    }
}

// MARK: - Memory cache

/// Decoded bitmaps keyed by URL + target, plus a small per-URL index of
/// which targets are cached so a request can be served by a larger
/// decode of the same page. NSCache is thread-safe; the index has its own
/// lock — hence `@unchecked Sendable`.
final class ImageMemoryCache: @unchecked Sendable {
    private final class Entry {
        let image: DecodedImage
        init(_ image: DecodedImage) { self.image = image }
    }

    /// Bounds the index; past this many URLs it is simply reset (lookups
    /// then fall back to exact keys until it refills).
    private static let maxIndexedURLs = 4096
    private static let maxVariantsPerURL = 6

    private let cache = NSCache<NSString, Entry>()
    private let variants = OSAllocatedUnfairLock<[String: [ImageRequest.Target]]>(initialState: [:])

    init(costLimit: Int) {
        cache.totalCostLimit = max(costLimit, 1)
    }

    private static func key(_ urlKey: String, _ target: ImageRequest.Target) -> NSString {
        // A space never appears in an absoluteString, so the join is unambiguous.
        switch target {
        case .fit(let width, let height): return "\(urlKey) fit:\(width)x\(height)" as NSString
        case .original: return "\(urlKey) original" as NSString
        }
    }

    func insert(_ image: DecodedImage, for request: ImageRequest) {
        let urlKey = request.url.absoluteString
        let px = image.pixelSize
        let cost = max(Int(px.width * px.height * 4), 1)
        cache.setObject(Entry(image), forKey: Self.key(urlKey, request.target), cost: cost)
        let target = request.target
        variants.withLock { index in
            if index[urlKey] == nil, index.count >= Self.maxIndexedURLs {
                index.removeAll(keepingCapacity: true)
            }
            var list = index[urlKey] ?? []
            list.removeAll { $0 == target }
            list.append(target)
            if list.count > Self.maxVariantsPerURL {
                list.removeFirst(list.count - Self.maxVariantsPerURL)
            }
            index[urlKey] = list
        }
    }

    /// Exact hit, else the smallest cached decode of the same URL that
    /// still covers the request.
    func covering(_ request: ImageRequest) -> DecodedImage? {
        let urlKey = request.url.absoluteString
        if let exact = cache.object(forKey: Self.key(urlKey, request.target)) {
            return exact.image
        }
        var best: DecodedImage?
        for target in targets(for: urlKey) where target != request.target {
            guard let entry = cache.object(forKey: Self.key(urlKey, target)),
                  entry.image.covers(request.target) else { continue }
            if let current = best, Self.area(current) <= Self.area(entry.image) { continue }
            best = entry.image
        }
        return best
    }

    /// The most detailed cached decode of `url`, at any target.
    func largest(for url: URL) -> DecodedImage? {
        let urlKey = url.absoluteString
        var best: DecodedImage?
        for target in targets(for: urlKey) {
            guard let entry = cache.object(forKey: Self.key(urlKey, target)) else { continue }
            if let current = best, Self.area(current) >= Self.area(entry.image) { continue }
            best = entry.image
        }
        return best
    }

    func removeAll() {
        cache.removeAllObjects()
        variants.withLock { $0.removeAll() }
    }

    private func targets(for urlKey: String) -> [ImageRequest.Target] {
        variants.withLock { $0[urlKey] ?? [] }
    }

    private static func area(_ image: DecodedImage) -> CGFloat {
        let px = image.pixelSize
        return px.width * px.height
    }
}
