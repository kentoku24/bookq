import CryptoKit
import Foundation
import UIKit

private struct ImageDataPayload: Sendable {
    var data: Data
    var revision: Int
    var cacheBacked = false
    var etag: String?
    var fetchedAt: Date?
    var fromOffline = false
}

private enum ImageRevalidationOutcome: Sendable {
    case notModified
    case changed(Data, etag: String?, revision: Int)
    case failed
}

/// Shared, lock-protected priority for one URL's in-flight work. A visible
/// load that coalesces onto a prefetch raises this token instead of cancelling
/// and restarting the network fetch; the gate reads the current value when a
/// permit is released, so queued waiters reorder without aborting transfers.
private final class ImagePriorityToken: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ value: Int) { self.value = value }

    func raise(to newValue: Int) {
        lock.lock()
        if newValue < value { value = newValue }
        lock.unlock()
    }

    var priority: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Priority-aware network concurrency gate. Lower priority numbers run first;
/// equal priorities remain FIFO. Permits transfer directly to a resumed waiter,
/// so `active` intentionally does not change in that path.
private actor NetworkGate {
    private struct Waiter {
        var token: ImagePriorityToken
        var order: Int
        var continuation: CheckedContinuation<Bool, Never>
    }

    private let limit: Int
    private var active = 0
    private var nextID = 0
    private var nextOrder = 0
    private var waiters: [Int: Waiter] = [:]

    init(limit: Int) { self.limit = max(1, limit) }

    /// Returns false without taking a permit when the awaiting task is
    /// cancelled before a permit is granted. Waiting callers are removed from
    /// the queue on cancellation instead of blocking behind invisible work.
    func acquire(token: ImagePriorityToken) async -> Bool {
        if Task.isCancelled { return false }
        if active < limit && waiters.isEmpty {
            active += 1
            return true
        }
        nextID += 1
        let id = nextID
        nextOrder += 1
        let order = nextOrder
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                waiters[id] = Waiter(token: token, order: order,
                                     continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.continuation.resume(returning: false)
        }
    }

    var waitingCount: Int { waiters.count }

    func release() {
        guard let next = waiters.min(by: { lhs, rhs in
            let lp = lhs.value.token.priority
            let rp = rhs.value.token.priority
            if lp != rp { return lp < rp }
            return lhs.value.order < rhs.value.order
        }) else {
            active = max(0, active - 1)
            return
        }
        waiters.removeValue(forKey: next.key)
        next.value.continuation.resume(returning: true)
    }
}

/// Media loading pipeline: compressed-byte disk persistence, prepared-image
/// memory reuse, offline-first resolution, in-flight dedupe, validation, and
/// generation-scoped prefetch. All mutable bookkeeping is guarded by one lock;
/// network waits, disk I/O, and image preparation happen outside that lock.
final class ImagePipeline: @unchecked Sendable {
    typealias Fetcher = @Sendable (URL, String?) async throws -> ImageFetchResult
    typealias OfflineResolver = @Sendable (URL) -> URL?

    static let shared = ImagePipeline(diskRoot: defaultDiskRoot())

    private let memory: ImageMemoryCache
    private let diskRoot: URL?
    private let diskCapacityBytes: Int64
    private let globalDiskCapacityBytes: Int64
    private let globalTrimWriteInterval: Int
    private let revalidateAfter: TimeInterval
    private let networkGate: NetworkGate
    private let decodeGate: NetworkGate

    private let lock = NSLock()
    private var scope: String?
    private var diskScope: String?
    private var diskMutationGenerations: [String: Int] = [:]
    private var diskCaches: [String: ImageDiskCache] = [:]
    private var diskCache: ImageDiskCache?
    private var fetcher: Fetcher?
    private var offlineResolver: OfflineResolver?
    private struct ImageTaskEntry {
        var id: UUID
        var urlKey: String
        var waiters: Set<UUID>
        var started = false
        var task: Task<UIImage?, Never>
    }

    private struct DataTaskEntry {
        var id: UUID
        var urlKey: String
        var waiters: Set<UUID>
        var started = false
        var task: Task<ImageDataPayload?, Never>
    }

    private var epoch = 0
    private var dataRevisions: [String: Int] = [:]
    private var dataTasks: [String: DataTaskEntry] = [:]
    private var imageTasks: [String: ImageTaskEntry] = [:]
    private var priorityTokens: [String: ImagePriorityToken] = [:]
    private var prefetchGenerations: [String: Int] = [:]
    private var prefetchTasks: [String: (generation: Int, task: Task<Void, Never>)] = [:]
    private var revalidationTasks: [String: (id: UUID, task: Task<ImageRevalidationOutcome, Never>)] = [:]
    /// After a failed conditional request (offline/dead server), wait before
    /// revalidating the same URL again so expired entries paint from cache
    /// instead of firing a validation request on every scroll/page display.
    private var revalidationBackoffUntil: [String: Date] = [:]
    /// Latest successful validation time per URL. A disk hit schedules
    /// revalidation asynchronously; if a 304 completes before the decode of the
    /// old disk payload is stored, the memory entry must inherit this newer
    /// timestamp rather than the payload's old fetchedAt.
    private var validatedAt: [String: Date] = [:]
    private var diskWritesSinceGlobalTrim = 0
    private var globalTrimScheduled = false
    private var globalTrimWaiters: [CheckedContinuation<Void, Never>] = []
    private var decodeStartHookForTesting: (@Sendable (ImageRequest) async -> Void)?

    init(diskRoot: URL?,
         memory: ImageMemoryCache = ImageMemoryCache(),
         revalidateAfter: TimeInterval = 24 * 60 * 60,
         networkLimit: Int = 4,
         diskCapacityBytes: Int64 = 1_000_000_000,
         globalDiskCapacityBytes: Int64 = 2_000_000_000,
         globalTrimWriteInterval: Int = 32) {
        self.diskRoot = diskRoot
        self.memory = memory
        self.revalidateAfter = revalidateAfter
        self.networkGate = NetworkGate(limit: networkLimit)
        // Bitmap preparation is CPU and memory intense. Keep it serial: many
        // small covers otherwise turn scrolling into a burst of concurrent
        // decodes, while reader pages can each allocate tens of MB.
        self.decodeGate = NetworkGate(limit: 1)
        self.diskCapacityBytes = diskCapacityBytes
        self.globalDiskCapacityBytes = globalDiskCapacityBytes
        self.globalTrimWriteInterval = max(1, globalTrimWriteInterval)
        if let diskRoot,
           diskRoot.standardizedFileURL == Self.defaultDiskRoot().standardizedFileURL {
            Self.removeLegacyDiskCacheIfNeeded()
        }
    }

    /// Older builds persisted media bytes under Application Support. Remove
    /// that backup-eligible directory once now that the cache lives under
    /// Caches (best effort, off the main path).
    static func removeLegacyDiskCacheIfNeeded() {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        removeLegacyDiskCache(in: support, fileManager: fm, background: true)
    }

    static func removeLegacyDiskCache(in applicationSupport: URL,
                                      fileManager: FileManager = .default,
                                      background: Bool = false) {
        let legacy = applicationSupport.appendingPathComponent(
            "BookqImageCache", isDirectory: true)
        guard fileManager.fileExists(atPath: legacy.path) else { return }
        if background {
            DispatchQueue.global(qos: .utility).async {
                try? fileManager.removeItem(at: legacy)
            }
        } else {
            try? fileManager.removeItem(at: legacy)
        }
    }

    /// Compressed image bytes are re-downloadable cache, not user data:
    /// keep them under Caches so they are excluded from iCloud/device
    /// backups and the OS can reclaim them under storage pressure.
    private static func defaultDiskRoot() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BookqImageCache", isDirectory: true)
    }

    private static func scopedDirectoryName(_ scope: String) -> String {
        String(SHA256.hash(data: Data(scope.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(24))
    }

    private func makeDiskCache(scope: String) -> ImageDiskCache? {
        diskRoot.map { root in
            var scoped = root.appendingPathComponent(
                Self.scopedDirectoryName(scope), isDirectory: true)
            // Keep the cache out of backups even if a caller injects a root
            // outside Caches (and defensively for older Application Support
            // directories that users may still have from an earlier build).
            try? FileManager.default.createDirectory(
                at: scoped, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? scoped.setResourceValues(values)
            return ImageDiskCache(root: scoped, capacityBytes: diskCapacityBytes)
        }
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Shared priority token for one URL while held under `lock`. Raising it
    /// reorders already-queued network/decode waiters without cancelling an
    /// in-flight transfer or decode.
    private func priorityTokenLocked(for urlKey: String,
                                     priority: Int) -> ImagePriorityToken {
        let token = priorityTokens[urlKey] ?? ImagePriorityToken(priority)
        priorityTokens[urlKey] = token
        token.raise(to: priority)
        return token
    }

    private func prunePriorityTokenLocked(for urlKey: String) {
        guard !dataTasks.values.contains(where: { $0.urlKey == urlKey }),
              !imageTasks.values.contains(where: { $0.urlKey == urlKey }) else { return }
        priorityTokens.removeValue(forKey: urlKey)
    }

    /// Configure the media scope. Reconfiguring the same scope preserves warm
    /// memory/disk; a scope change isolates the disk namespace and invalidates
    /// every decoded/in-flight result from the old account/server.
    func configure(scope: String,
                   fetcher: @escaping Fetcher,
                   offlineResolver: OfflineResolver?) {
        let result: (cancel: (() -> Void)?, createdRoot: URL?) = locked {
            var cancels: [() -> Void] = []
            let changed = self.scope != scope
            if changed {
                cancels.append(invalidateLocked())
                self.scope = scope
            }
            var createdRoot: URL?
            if diskScope != scope {
                diskScope = scope
                if let existing = diskCaches[scope] {
                    diskCache = existing
                } else {
                    let created = makeDiskCache(scope: scope)
                    diskCache = created
                    if let created {
                        diskCaches[scope] = created
                        createdRoot = diskRoot
                    }
                }
            }
            self.fetcher = fetcher
            self.offlineResolver = offlineResolver
            let cancel: (() -> Void)?
            if cancels.isEmpty {
                cancel = nil
            } else {
                cancel = { cancels.forEach { $0() } }
            }
            return (cancel, createdRoot)
        }
        result.cancel?()
        // Bound total cache growth across inactive server/account scopes,
        // not just the active scope's 1GB cap. Runs off the main path on
        // scope creation and periodically after disk writes.
        if result.createdRoot != nil {
            triggerGlobalTrim()
        }
    }

    private struct GlobalTrimPlan: Sendable {
        var root: URL
        var limit: Int64
        var excluding: URL?
    }

    /// Active scope is excluded from global trimming: its own actor cache
    /// browses/clears it with generation checks and keeps its estimate.
    private func globalTrimPlanLocked() -> GlobalTrimPlan? {
        guard let root = diskRoot else { return nil }
        let active = (diskScope ?? scope).map {
            root.appendingPathComponent(Self.scopedDirectoryName($0),
                                        isDirectory: true)
        }
        return GlobalTrimPlan(root: root, limit: globalDiskCapacityBytes,
                              excluding: active)
    }

    /// Coalesced background trim across inactive scopes. Triggered on scope
    /// creation and after enough disk writes that existing scopes can grow
    /// past the global cap without a new scope ever being opened.
    private func triggerGlobalTrim() {
        let plan: GlobalTrimPlan? = locked {
            // With a single scope its own 1GB cap already bounds total bytes;
            // scanning the whole cache after every N writes would evict nothing.
            guard diskCaches.count > 1,
                  !globalTrimScheduled,
                  let plan = globalTrimPlanLocked() else { return nil }
            globalTrimScheduled = true
            diskWritesSinceGlobalTrim = 0
            return plan
        }
        if let plan { startGlobalTrim(plan) }
    }

    private func noteDiskWriteAndMaybePlanGlobalTrim() -> GlobalTrimPlan? {
        locked {
            guard diskRoot != nil, globalTrimWriteInterval > 0 else { return nil }
            diskWritesSinceGlobalTrim += 1
            guard diskCaches.count > 1,
                  !globalTrimScheduled,
                  diskWritesSinceGlobalTrim >= globalTrimWriteInterval,
                  let plan = globalTrimPlanLocked() else { return nil }
            diskWritesSinceGlobalTrim = 0
            globalTrimScheduled = true
            return plan
        }
    }

    private func startGlobalTrim(_ plan: GlobalTrimPlan) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            ImageDiskCache.trimGlobal(
                root: plan.root, limitBytes: plan.limit,
                excludingScopeDirectory: plan.excluding)
            self?.finishGlobalTrim()
        }
    }

    private func finishGlobalTrim() {
        let outcome: (next: GlobalTrimPlan?,
                      waiters: [CheckedContinuation<Void, Never>]) = locked {
            globalTrimScheduled = false
            if diskCaches.count > 1,
               diskWritesSinceGlobalTrim >= globalTrimWriteInterval,
               let plan = globalTrimPlanLocked() {
                diskWritesSinceGlobalTrim = 0
                globalTrimScheduled = true
                return (plan, [])
            }
            let waiters = globalTrimWaiters
            globalTrimWaiters.removeAll()
            return (nil, waiters)
        }
        outcome.waiters.forEach { $0.resume() }
        if let next = outcome.next { startGlobalTrim(next) }
    }

    /// Test seam: waits until no coalesced global trim is queued/running.
    func waitForGlobalTrimForTesting() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let scheduled: Bool = locked {
                if globalTrimScheduled {
                    globalTrimWaiters.append(continuation)
                    return true
                }
                return false
            }
            if !scheduled { continuation.resume() }
        }
    }

    /// Clear in-memory/in-flight bookkeeping while holding the lock and return
    /// a closure that cancels the collected tasks. Task.cancel() runs
    /// cancellation handlers synchronously, and those handlers re-enter this
    /// pipeline's lock (`release*Waiter`), so cancellation must happen only
    /// after the lock has been released.
    private func invalidateLocked() -> () -> Void {
        epoch += 1
        dataRevisions.removeAll()
        priorityTokens.removeAll()
        revalidationBackoffUntil.removeAll()
        validatedAt.removeAll()
        memory.clear()
        var cancels: [() -> Void] = []
        for entry in imageTasks.values {
            cancels.append { entry.task.cancel() }
        }
        imageTasks.removeAll()
        for entry in dataTasks.values {
            cancels.append { entry.task.cancel() }
        }
        dataTasks.removeAll()
        for entry in prefetchTasks.values {
            cancels.append { entry.task.cancel() }
        }
        prefetchTasks.removeAll()
        for entry in revalidationTasks.values {
            cancels.append { entry.task.cancel() }
        }
        revalidationTasks.removeAll()
        return { cancels.forEach { $0() } }
    }

    func clearMemoryAndInFlight() {
        let cancel = locked { invalidateLocked() }
        cancel()
    }

    /// Synchronously make the active disk generation cold, returning the
    /// actor that must physically delete it. The generation check makes the
    /// clear immediate for readers/writers even while deletion is queued.
    private func prepareDiskClear() -> ImageDiskCache? {
        let result: (disk: ImageDiskCache?, cancel: () -> Void) = locked {
            let cancel = invalidateLocked()
            guard let scope else { return (nil, cancel) }
            let next = (diskMutationGenerations[scope] ?? 0) + 1
            diskMutationGenerations[scope] = next
            return (diskCache, cancel)
        }
        result.cancel()
        return result.disk
    }

    /// Active cache plus its scope-local clear generation. Generations are
    /// per scope so clearing one account/server never makes another scope's
    /// warm bytes permanently unreadable.
    private func activeDiskState() -> (disk: ImageDiskCache?, generation: Int) {
        locked {
            let generation = diskScope.flatMap { diskMutationGenerations[$0] } ?? 0
            return (diskCache, generation)
        }
    }

    /// Cold-cache escape hatch for measurement/manual diagnostics. The same
    /// scoped directory is cleared in place; no measurement generation is
    /// reselected after an app restart.
    func clearMemoryInFlightAndScopedDisk() {
        guard let disk = prepareDiskClear() else { return }
        Task { try? await disk.clear() }
    }

    /// User-facing variant used when the caller needs the physical deletion
    /// to have completed before reporting usage or continuing.
    func clearMemoryInFlightAndScopedDiskAndWait() async {
        guard let disk = prepareDiskClear() else { return }
        try? await disk.clear()
    }

    /// Size of the active scoped compressed-byte namespace. Offline download
    /// bytes are deliberately excluded; they are user-managed works, not cache.
    func scopedDiskUsageBytes() async -> Int64 {
        let disk = locked { diskCache }
        return await disk?.usageBytes() ?? 0
    }

    func cachedImage(for request: ImageRequest) -> UIImage? {
        memory.image(forKey: request.cacheKey, purpose: request.purpose)
    }

    /// Whether a visible memory hit still needs an async validation pass.
    /// Callers use this to keep fresh hits on the zero-task hot path while
    /// retaining their pixels as placeholders for expired entries.
    func cachedImageNeedsRevalidation(for request: ImageRequest) -> Bool {
        guard let entry = memory.entry(forKey: request.cacheKey,
                                       purpose: request.purpose) else { return false }
        return shouldRevalidateMemory(entry, url: request.url)
    }

    func load(_ request: ImageRequest) async -> UIImage? {
        await load(request, priority: 0)
    }

    private func load(_ request: ImageRequest, priority: Int) async -> UIImage? {
        if Task.isCancelled { return nil }
        if let hit = memory.entry(forKey: request.cacheKey, purpose: request.purpose) {
            guard shouldRevalidateMemory(hit, url: request.url) else { return hit.image }
            return await loadMemoryHitWithRevalidation(
                request, entry: hit, priority: priority)
        }
        let waiter = UUID()
        guard let acquired = acquireImageTask(
            for: request, priority: priority, waiter: waiter) else { return nil }
        let task = acquired.task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            self.releaseImageWaiter(key: request.cacheKey, waiter: waiter)
        }
        releaseImageWaiter(key: request.cacheKey, waiter: waiter)
        return Task.isCancelled ? nil : result
    }

    private func shouldRevalidateMemory(_ entry: ImageMemoryEntry,
                                        url: URL? = nil) -> Bool {
        guard entry.etag != nil, let fetchedAt = entry.fetchedAt else { return false }
        guard Date().timeIntervalSince(fetchedAt) >= revalidateAfter else { return false }
        if let url {
            return locked {
                (revalidationBackoffUntil[url.absoluteString] ?? .distantPast) <= Date()
            }
        }
        return true
    }

    /// The synchronous memory hit has already painted. This awaited path can
    /// afford one conditional request: 304 returns the same bitmap after
    /// refreshing its validation time, while changed bytes are decoded and
    /// delivered back to the still-visible cell/page.
    private func loadMemoryHitWithRevalidation(
        _ request: ImageRequest,
        entry: ImageMemoryEntry,
        priority: Int
    ) async -> UIImage? {
        guard let etag = entry.etag else { return entry.image }
        let ticket = currentEpoch()
        let (disk, diskGeneration) = activeDiskState()
        let task = revalidationTask(
            for: request.url,
            etag: etag,
            disk: disk,
            diskGeneration: diskGeneration,
            epoch: ticket)
        let outcome = await task.value
        guard currentEpoch() == ticket, !Task.isCancelled else { return nil }
        switch outcome {
        case .notModified:
            return entry.image
        case .failed:
            return entry.image
        case .changed(let data, let newETag, let revision):
            // No shared task owns this one-off decode; use a local token so
            // it cannot leave an entry in `priorityTokens` that no task
            // will prune.
            return await decodeAndStore(
                request,
                payload: ImageDataPayload(
                    data: data,
                    revision: revision,
                    cacheBacked: true,
                    etag: newETag,
                    fetchedAt: Date()),
                token: ImagePriorityToken(priority),
                epoch: ticket)
        }
    }

    /// Atomic check-or-insert for decoded-image tasks. A visible load that
    /// coalesces onto an older prefetch raises the shared URL priority token
    /// (queued gate waiters reorder; the in-flight fetch continues) instead of
    /// cancelling and restarting it. Waiters are tracked so cancelling every
    /// waiter cancels the shared work instead of letting it run invisibly.
    private func acquireImageTask(
        for request: ImageRequest,
        priority: Int,
        waiter: UUID
    ) -> (task: Task<UIImage?, Never>, token: ImagePriorityToken)? {
        locked {
            if Task.isCancelled { return nil }
            let key = request.cacheKey
            let urlKey = request.url.absoluteString
            let token = priorityTokenLocked(for: urlKey, priority: priority)
            if var existing = imageTasks[key] {
                existing.waiters.insert(waiter)
                imageTasks[key] = existing
                return (existing.task, token)
            }
            let id = UUID()
            let ticket = epoch
            let task = Task<UIImage?, Never> {
                let result = await self.performLoad(
                    request, key: key, id: id,
                    token: token, priority: priority, epoch: ticket)
                self.finishImageTask(key: key, id: id)
                return result
            }
            imageTasks[key] = ImageTaskEntry(
                id: id, urlKey: urlKey, waiters: [waiter], task: task)
            return (task, token)
        }
    }

    private func markImageTaskStarted(key: String, id: UUID) {
        locked {
            guard imageTasks[key]?.id == id else { return }
            imageTasks[key]?.started = true
        }
    }

    private func releaseImageWaiter(key: String, waiter: UUID) {
        let cancel: (() -> Void)? = locked {
            guard var entry = imageTasks[key],
                  entry.waiters.remove(waiter) != nil else { return nil }
            if entry.waiters.isEmpty {
                if entry.started {
                    // Decode already began: let it finish and publish to
                    // memory so the next plan/visible load reuses the bitmap
                    // instead of decoding the page again.
                    imageTasks[key] = entry
                    return nil
                }
                imageTasks.removeValue(forKey: key)
                prunePriorityTokenLocked(for: entry.urlKey)
                let task = entry.task
                return { task.cancel() }
            }
            imageTasks[key] = entry
            return nil
        }
        cancel?()
    }

    private func finishImageTask(key: String, id: UUID) {
        locked {
            guard let entry = imageTasks[key], entry.id == id else { return }
            imageTasks.removeValue(forKey: key)
            prunePriorityTokenLocked(for: entry.urlKey)
        }
    }

    private func performLoad(_ request: ImageRequest,
                             key: String,
                             id: UUID,
                             token: ImagePriorityToken,
                             priority: Int,
                             epoch ticket: Int) async -> UIImage? {
        guard let payload = await data(
            for: request, priority: priority, token: token, epoch: ticket),
              currentEpoch() == ticket,
              !Task.isCancelled else { return nil }
        if let decoded = await decodeAndStore(
            request,
            payload: payload,
            token: token,
            epoch: ticket,
            imageTask: (key, id)) {
            return decoded
        }
        // A corrupt/unreadable offline download must not permanently wedge a
        // page at the failure badge: retry once from the network.
        guard payload.fromOffline, currentEpoch() == ticket, !Task.isCancelled else {
            return nil
        }
        guard let networkPayload = await data(
            for: request, priority: priority, token: token, epoch: ticket,
            allowOffline: false),
              currentEpoch() == ticket, !Task.isCancelled else { return nil }
        return await decodeAndStore(
            request,
            payload: networkPayload,
            token: token,
            epoch: ticket,
            imageTask: (key, id))
    }

    /// Upper bound for one decoded page rendition. The page memory cache is
    /// 320MiB; 10MP × 4 bytes ≈ 40MB per page lets a spread-mode full
    /// corridor of 6 pages (240MB) plus a concurrent 1600-wide fast corridor
    /// (≈92MB) fit without evicting itself, while still preserving tall
    /// portrait pages (10MP gives e.g. 2582×3873 for a 6000×9000 original
    /// instead of squeezing to a 4096 long edge).
    static let maxDecodedPagePixels = 10_000_000

    private static func decodeLimits(
        for request: ImageRequest
    ) -> (maxWidth: Int?, pixelBudget: Int?) {
        switch request.purpose {
        case .cover:
            // Covers are small cells; a 1MP budget avoids decoding a full page
            // when an offline /thumb/ URL resolves to a downloaded page file.
            return (nil, 1024 * 1024)
        case .pageFast:
            // Respect the server rendition's requested *width* instead of
            // shrinking a portrait page by its longer edge. The page budget
            // still bounds very large offline/normalized sources.
            return (max(request.variantWidth ?? 1600, 1), maxDecodedPagePixels)
        case .pageFull:
            // Full pages retain zoom detail under the page pixel budget so a
            // spread-mode preheat corridor does not overflow the page cache.
            return (nil, maxDecodedPagePixels)
        }
    }

    /// Decode compressed bytes off the main thread and store the prepared
    /// image only when its byte revision is still current. The revision check
    /// and memory insertion are one pipeline-lock critical section so a
    /// revalidation cannot remove the old rendition and then be overwritten
    /// by a slower decode of those same old bytes.
    private func decodeAndStore(_ request: ImageRequest,
                                payload: ImageDataPayload,
                                token: ImagePriorityToken,
                                epoch ticket: Int,
                                imageTask: (key: String, id: UUID)? = nil) async -> UIImage? {
        let limits = Self.decodeLimits(for: request)
        let hook = locked { decodeStartHookForTesting }
        let decoded: UIImage?? = await withDecodePermit(token: token) {
            if let imageTask {
                self.markImageTaskStarted(key: imageTask.key, id: imageTask.id)
            }
            if let hook { await hook(request) }
            return ImageDecoder.decode(
                payload.data,
                maxWidth: limits.maxWidth,
                pixelBudget: limits.pixelBudget)
        }
        // Outer nil means the waiter was cancelled before a decode permit was
        // granted — not corrupt bytes, so do not evict cached payloads.
        guard let gateResult = decoded else { return nil }
        guard let prepared = gateResult else {
            await evictUndecodableBytes(for: request, payload: payload)
            return nil
        }
        guard currentEpoch() == ticket,
              !Task.isCancelled else { return nil }
        _ = locked {
            let urlKey = request.url.absoluteString
            guard (dataRevisions[urlKey] ?? 0) == payload.revision
            else { return false }
            let validated = validatedAt[urlKey]
            let fetchedAt: Date?
            if let validated, validated > (payload.fetchedAt ?? .distantPast) {
                fetchedAt = validated
            } else {
                fetchedAt = payload.fetchedAt
            }
            memory.set(
                prepared,
                forKey: request.cacheKey,
                url: request.url,
                purpose: request.purpose,
                etag: payload.etag,
                fetchedAt: fetchedAt)
            return true
        }
        return prepared
    }

    /// Decode failure after a 200 means the compressed bytes themselves are
    /// not a usable image. Keep offline downloads untouched, but evict a
    /// byte-identical pipeline-cache entry so the next user retry can reach a
    /// repaired server object instead of poisoning the disk cache forever.
    private func evictUndecodableBytes(for request: ImageRequest,
                                       payload: ImageDataPayload) async {
        guard payload.cacheBacked,
              currentRevision(for: request.url) == payload.revision else { return }
        let disk = locked { diskCache }
        await disk?.remove(
            forKey: request.url.absoluteString,
            expectedData: payload.data)
    }

    /// Fetch compressed bytes only. Useful for warming the reader corridor or
    /// upcoming covers without paying decoded-page memory.
    func warm(_ request: ImageRequest) async {
        guard cachedImage(for: request) == nil else { return }
        _ = await data(
            for: request, priority: 1, token: nil, epoch: currentEpoch())
    }

    /// Fetch compressed bytes. `token` is supplied by callers that already
    /// own a shared URL token (page loading); byte-warm callers pass nil and
    /// the token is created only inside the locked acquisition with a task.
    private func data(for request: ImageRequest,
                      priority: Int,
                      token existingToken: ImagePriorityToken?,
                      epoch ticket: Int,
                      allowOffline: Bool = true) async -> ImageDataPayload? {
        if Task.isCancelled { return nil }
        let urlKey = request.url.absoluteString
        if allowOffline,
           let resolver = locked({ offlineResolver }),
           let local = resolver(request.url) {
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: local)
            }.value
            if let data {
                return ImageDataPayload(
                    data: data,
                    revision: currentRevision(for: request.url),
                    fromOffline: true)
            }
            // Unreadable offline file → fall through to the network leg.
        }

        let waiter = UUID()
        guard let task = acquireDataTask(
            for: request, key: urlKey, priority: priority,
            token: existingToken, epoch: ticket, waiter: waiter) else { return nil }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            self.releaseDataWaiter(key: urlKey, waiter: waiter)
        }
        releaseDataWaiter(key: urlKey, waiter: waiter)
        return Task.isCancelled ? nil : result
    }

    /// Atomic check-or-insert for compressed-byte tasks keyed by URL. Separate
    /// decoded renditions share one network/disk fetch; a higher-priority
    /// waiter raises the shared URL token so queued gate waiters reorder
    /// instead of aborting a transfer that is already in flight.
    private func acquireDataTask(for request: ImageRequest,
                                 key urlKey: String,
                                 priority: Int,
                                 token: ImagePriorityToken?,
                                 epoch ticket: Int,
                                 waiter: UUID) -> Task<ImageDataPayload?, Never>? {
        locked {
            if Task.isCancelled { return nil }
            let sharedToken: ImagePriorityToken
            if let token {
                sharedToken = token
                priorityTokens[urlKey] = token
                token.raise(to: priority)
            } else {
                sharedToken = priorityTokenLocked(
                    for: urlKey, priority: priority)
            }
            if var existing = dataTasks[urlKey] {
                existing.waiters.insert(waiter)
                dataTasks[urlKey] = existing
                return existing.task
            }
            let id = UUID()
            let task = Task<ImageDataPayload?, Never> {
                let result = await self.performData(
                    request, key: urlKey, id: id,
                    token: sharedToken, epoch: ticket)
                self.finishDataTask(key: urlKey, id: id)
                return result
            }
            dataTasks[urlKey] = DataTaskEntry(
                id: id, urlKey: urlKey, waiters: [waiter], task: task)
            return task
        }
    }

    private func releaseDataWaiter(key: String, waiter: UUID) {
        let cancel: (() -> Void)? = locked {
            guard var entry = dataTasks[key],
                  entry.waiters.remove(waiter) != nil else { return nil }
            if entry.waiters.isEmpty {
                if entry.started {
                    // A transfer that already acquired the network permit and
                    // started fetching must finish and persist its bytes even
                    // if a prefetch plan replacement/cancellation dropped
                    // every waiter. Keep the entry joinable until it finishes.
                    dataTasks[key] = entry
                    return nil
                }
                dataTasks.removeValue(forKey: key)
                prunePriorityTokenLocked(for: entry.urlKey)
                let task = entry.task
                return { task.cancel() }
            }
            dataTasks[key] = entry
            return nil
        }
        cancel?()
    }

    private func finishDataTask(key: String, id: UUID) {
        locked {
            guard let entry = dataTasks[key], entry.id == id else { return }
            dataTasks.removeValue(forKey: key)
            prunePriorityTokenLocked(for: entry.urlKey)
        }
    }

    private func performData(_ request: ImageRequest,
                             key urlKey: String,
                             id taskID: UUID,
                             token: ImagePriorityToken,
                             epoch ticket: Int) async -> ImageDataPayload? {
        let (disk, diskGeneration) = activeDiskState()
        if let diskRead = await disk?.entryWithMutationGeneration(forKey: urlKey),
           diskRead.generation == diskGeneration,
           let entry = diskRead.entry {
            scheduleRevalidationIfNeeded(
                for: request.url, key: urlKey, entry: entry,
                disk: disk, diskGeneration: diskGeneration, epoch: ticket)
            return ImageDataPayload(
                data: entry.data,
                revision: currentRevision(for: request.url),
                cacheBacked: true,
                etag: entry.etag,
                fetchedAt: entry.fetchedAt)
        }

        let result: ImageDataPayload?? = await withNetworkPermit(token: token) {
            // A queued request can be satisfied by another fetch while waiting.
            if let diskRead = await disk?.entryWithMutationGeneration(forKey: urlKey),
               diskRead.generation == diskGeneration,
               let entry = diskRead.entry {
                scheduleRevalidationIfNeeded(
                    for: request.url, key: urlKey, entry: entry,
                    disk: disk, diskGeneration: diskGeneration, epoch: ticket)
                return ImageDataPayload(
                    data: entry.data,
                    revision: currentRevision(for: request.url),
                    cacheBacked: true,
                    etag: entry.etag,
                    fetchedAt: entry.fetchedAt)
            }

            let fetcher: Fetcher? = locked {
                guard epoch == ticket, !Task.isCancelled,
                      let entry = dataTasks[urlKey], entry.id == taskID else {
                    return nil
                }
                // From here the transfer has started: waiter cancellation
                // releases the waiter but lets this shared task finish.
                dataTasks[urlKey]?.started = true
                return fetcher
            }
            guard let fetcher else { return nil }
            do {
                let result = try await fetcher(request.url, nil)
                guard currentEpoch() == ticket, !Task.isCancelled else { return nil }
                switch result {
                case .data(let data, let etag):
                    // Disk persistence is an optimization. A full/broken cache
                    // directory must never turn otherwise valid network bytes
                    // into an image-load failure.
                    var stored = false
                    if let disk {
                        stored = (try? await disk.store(
                            data, etag: etag, forKey: urlKey,
                            expectedGeneration: diskGeneration)) ?? false
                    }
                    if stored,
                       let plan = self.noteDiskWriteAndMaybePlanGlobalTrim() {
                        self.startGlobalTrim(plan)
                    }
                    let revision = bumpRevision(for: request.url)
                    return ImageDataPayload(
                        data: data,
                        revision: revision,
                        cacheBacked: true,
                        etag: etag,
                        fetchedAt: Date())
                case .notModified:
                    return nil
                }
            } catch {
                return nil
            }
        }
        return result ?? nil
    }



    /// Decode preparation has its own serial gate. Network parallelism must
    /// not translate into unbounded simultaneous bitmap allocations. Returns
    /// nil when the awaiting task is cancelled before a permit is granted.
    private func withDecodePermit<T>(token: ImagePriorityToken,
                                     _ operation: () async -> T) async -> T? {
        guard await decodeGate.acquire(token: token) else { return nil }
        let result = await operation()
        await decodeGate.release()
        return result
    }

    /// Serialize network work through the priority gate and release the permit
    /// in-order even when the operation contains multiple suspension points.
    private func withNetworkPermit<T>(token: ImagePriorityToken,
                                      _ operation: () async -> T) async -> T? {
        guard await networkGate.acquire(token: token) else { return nil }
        let result = await operation()
        await networkGate.release()
        return result
    }

    private func scheduleRevalidationIfNeeded(for url: URL,
                                              key: String,
                                              entry: DiskImageEntry,
                                              disk: ImageDiskCache?,
                                              diskGeneration: Int,
                                              epoch ticket: Int) {
        guard let etag = entry.etag,
              Date().timeIntervalSince(entry.fetchedAt) >= revalidateAfter else { return }
        let backedOff = locked {
            (revalidationBackoffUntil[url.absoluteString] ?? .distantPast) > Date()
        }
        guard !backedOff else { return }
        _ = revalidationTask(
            for: url, key: key, etag: etag, disk: disk,
            diskGeneration: diskGeneration, epoch: ticket)
    }

    /// Atomic check-or-insert for conditional requests. Disk hits share the
    /// same task with stale memory hits, while the epoch prefix prevents a
    /// replaced server/account scope from joining the old scope's validation.
    private func revalidationTask(for url: URL,
                                  key: String? = nil,
                                  etag: String,
                                  disk: ImageDiskCache?,
                                  diskGeneration: Int,
                                  epoch ticket: Int) -> Task<ImageRevalidationOutcome, Never> {
        let urlKey = key ?? url.absoluteString
        let taskKey = "\(ticket)|\(urlKey)"
        return locked {
            if let existing = revalidationTasks[taskKey] {
                return existing.task
            }
            let id = UUID()
            let task = Task<ImageRevalidationOutcome, Never> {
                let outcome = await self.performRevalidation(
                    url: url,
                    key: urlKey,
                    etag: etag,
                    disk: disk,
                    diskGeneration: diskGeneration,
                    epoch: ticket)
                self.finishRevalidation(key: taskKey, id: id)
                return outcome
            }
            revalidationTasks[taskKey] = (id, task)
            return task
        }
    }

    private func performRevalidation(url: URL,
                                     key: String,
                                     etag: String,
                                     disk: ImageDiskCache?,
                                     diskGeneration: Int,
                                     epoch ticket: Int) async -> ImageRevalidationOutcome {
        let revalidationToken = ImagePriorityToken(2)
        let outcome: ImageRevalidationOutcome?? = await withNetworkPermit(token: revalidationToken) {
            guard currentEpoch() == ticket,
                  !Task.isCancelled,
                  let fetcher = locked({ fetcher }) else { return .failed }
            do {
                let result = try await fetcher(url, etag)
                guard currentEpoch() == ticket, !Task.isCancelled else { return .failed }
                switch result {
                case .notModified:
                    let validated = Date()
                    // Publish the validation time before memory.markValidated:
                    // a slow decode entering decodeAndStore concurrently must
                    // see the fresh stamp before it can store the old payload.
                    locked {
                        validatedAt[url.absoluteString] = validated
                        revalidationBackoffUntil.removeValue(forKey: url.absoluteString)
                    }
                    await disk?.markValidated(
                        forKey: key, expectedGeneration: diskGeneration)
                    memory.markValidated(forURL: url, at: validated)
                    return .notModified
                case .data(let data, let newETag):
                    var stored = false
                    if let disk {
                        stored = (try? await disk.store(
                            data, etag: newETag, forKey: key,
                            expectedGeneration: diskGeneration)) ?? false
                    }
                    if stored,
                       let plan = self.noteDiskWriteAndMaybePlanGlobalTrim() {
                        self.startGlobalTrim(plan)
                    }
                    let revision = bumpRevisionAndRemoveMemory(for: url)
                    locked {
                        validatedAt[url.absoluteString] = Date()
                        revalidationBackoffUntil.removeValue(forKey: url.absoluteString)
                    }
                    return .changed(data, etag: newETag, revision: revision)
                }
            } catch {
                // Validation failure never invalidates the usable cached bytes;
                // back off so an unreachable server does not trigger a storm.
                return .failed
            }
        }
        let resolved = (outcome ?? nil) ?? .failed
        if case .failed = resolved, !Task.isCancelled {
            locked {
                revalidationBackoffUntil[url.absoluteString] =
                    Date().addingTimeInterval(5 * 60)
            }
        }
        return resolved
    }

    private func finishRevalidation(key: String, id: UUID) {
        locked {
            if revalidationTasks[key]?.id == id {
                revalidationTasks.removeValue(forKey: key)
            }
        }
    }

    /// Generation-scoped byte/decode prefetch. A new corridor logically
    /// replaces the old one; already-visible shared loads are independently
    /// deduped and are not removed.
    func prefetch(_ requests: [ImageRequest], namespace: String, decode: Bool) {
        let setup: (generation: Int, oldTask: Task<Void, Never>?) = locked {
            let next = (prefetchGenerations[namespace] ?? 0) + 1
            prefetchGenerations[namespace] = next
            let old = prefetchTasks[namespace]?.task
            return (next, old)
        }
        let generation = setup.generation
        let ticket = currentEpoch()
        let priority = decode ? 1 : 3
        let task = Task<Void, Never> {
            for request in requests {
                if Task.isCancelled { break }
                guard self.prefetchGeneration(for: namespace) == generation else { break }
                if decode {
                    _ = await self.load(request, priority: priority)
                } else {
                    _ = await self.data(
                        for: request, priority: priority, token: nil, epoch: ticket)
                }
                if Task.isCancelled { break }
                guard self.prefetchGeneration(for: namespace) == generation else { break }
            }
            self.finishPrefetch(namespace: namespace, generation: generation)
        }
        locked {
            prefetchTasks[namespace] = (generation, task)
        }
        // Drop waiters from the old plan immediately. A fetch that already
        // acquired the network permit is marked started and survives waiter
        // cancellation to finish and persist its bytes; requests still queued
        // at the gate are removed and never start.
        setup.oldTask?.cancel()
    }

    private func prefetchGeneration(for namespace: String) -> Int {
        locked { prefetchGenerations[namespace] ?? 0 }
    }

    private func finishPrefetch(namespace: String, generation: Int) {
        locked {
            if prefetchTasks[namespace]?.generation == generation {
                prefetchTasks.removeValue(forKey: namespace)
            }
        }
    }

    /// Test seams for deterministic prefetch completion and token-leak checks.
    func waitForPrefetchForTesting(namespace: String) async {
        let task = locked { prefetchTasks[namespace]?.task }
        await task?.value
    }

    func priorityTokenCountForTesting() -> Int {
        locked { priorityTokens.count }
    }

    func setDecodeStartHookForTesting(
        _ hook: (@Sendable (ImageRequest) async -> Void)?
    ) {
        locked { decodeStartHookForTesting = hook }
    }

    func networkWaitingCountForTesting() async -> Int {
        await networkGate.waitingCount
    }

    func priorityOfQueuedDataTaskForTesting(urlKey: String) -> Int? {
        locked { priorityTokens[urlKey]?.priority }
    }

    func revalidationTaskCountForTesting() -> Int {
        locked { revalidationTasks.count }
    }

    private func currentEpoch() -> Int {
        locked { epoch }
    }

    private func currentRevision(for url: URL) -> Int {
        locked { dataRevisions[url.absoluteString] ?? 0 }
    }

    private func bumpRevision(for url: URL) -> Int {
        locked {
            let next = (dataRevisions[url.absoluteString] ?? 0) + 1
            dataRevisions[url.absoluteString] = next
            return next
        }
    }

    /// Revalidated replacement bytes invalidate every old decoded rendition
    /// atomically with their revision bump. A slow decode of the previous
    /// bytes then fails its still-current check instead of reinserting them.
    private func bumpRevisionAndRemoveMemory(for url: URL) -> Int {
        locked {
            let next = (dataRevisions[url.absoluteString] ?? 0) + 1
            dataRevisions[url.absoluteString] = next
            memory.removeAll(forURL: url)
            return next
        }
    }
}
