import CryptoKit
import Foundation
import UIKit

private struct ImageDataPayload: Sendable {
    var data: Data
    var revision: Int
    var cacheBacked = false
    var etag: String?
    var fetchedAt: Date?
}

private enum ImageRevalidationOutcome: Sendable {
    case notModified
    case changed(Data, etag: String?, revision: Int)
    case failed
}

/// Priority-aware network concurrency gate. Lower priority numbers run first;
/// equal priorities remain FIFO. Permits transfer directly to a resumed waiter,
/// so `active` intentionally does not change in that path.
private actor NetworkGate {
    private struct Waiter {
        var priority: Int
        var order: Int
        var continuation: CheckedContinuation<Void, Never>
    }

    private let limit: Int
    private var active = 0
    private var nextOrder = 0
    private var waiters: [Waiter] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire(priority: Int) async {
        if active < limit && waiters.isEmpty {
            active += 1
            return
        }
        nextOrder += 1
        let order = nextOrder
        await withCheckedContinuation { continuation in
            waiters.append(Waiter(priority: priority, order: order,
                                  continuation: continuation))
            waiters.sort {
                if $0.priority != $1.priority { return $0.priority < $1.priority }
                return $0.order < $1.order
            }
        }
    }

    func release() {
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.continuation.resume()
        } else {
            active = max(0, active - 1)
        }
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
    private var epoch = 0
    private var dataRevisions: [String: Int] = [:]
    private var dataTasks: [String: (id: UUID, task: Task<ImageDataPayload?, Never>)] = [:]
    private var imageTasks: [String: (id: UUID, task: Task<UIImage?, Never>)] = [:]
    private var prefetchGenerations: [String: Int] = [:]
    private var prefetchTasks: [String: (generation: Int, task: Task<Void, Never>)] = [:]
    private var revalidationTasks: [String: (id: UUID, task: Task<ImageRevalidationOutcome, Never>)] = [:]

    init(diskRoot: URL?,
         memory: ImageMemoryCache = ImageMemoryCache(),
         revalidateAfter: TimeInterval = 24 * 60 * 60,
         networkLimit: Int = 4,
         diskCapacityBytes: Int64 = 1_000_000_000) {
        self.diskRoot = diskRoot
        self.memory = memory
        self.revalidateAfter = revalidateAfter
        self.networkGate = NetworkGate(limit: networkLimit)
        // Bitmap preparation is CPU and memory intense. Keep it serial: many
        // small covers otherwise turn scrolling into a burst of concurrent
        // decodes, while reader pages can each allocate tens of MB.
        self.decodeGate = NetworkGate(limit: 1)
        self.diskCapacityBytes = diskCapacityBytes
    }

    private static func defaultDiskRoot() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask)[0]
            .appendingPathComponent("BookqImageCache", isDirectory: true)
    }

    private static func scopedDirectoryName(_ scope: String) -> String {
        String(SHA256.hash(data: Data(scope.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(24))
    }

    private func makeDiskCache(scope: String) -> ImageDiskCache? {
        diskRoot.map {
            ImageDiskCache(
                root: $0.appendingPathComponent(
                    Self.scopedDirectoryName(scope), isDirectory: true),
                capacityBytes: diskCapacityBytes)
        }
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Configure the media scope. Reconfiguring the same scope preserves warm
    /// memory/disk; a scope change isolates the disk namespace and invalidates
    /// every decoded/in-flight result from the old account/server.
    func configure(scope: String,
                   fetcher: @escaping Fetcher,
                   offlineResolver: OfflineResolver?) {
        locked {
            let changed = self.scope != scope
            if changed {
                invalidateLocked()
                self.scope = scope
            }
            if diskScope != scope {
                diskScope = scope
                if let existing = diskCaches[scope] {
                    diskCache = existing
                } else {
                    let created = makeDiskCache(scope: scope)
                    diskCache = created
                    if let created { diskCaches[scope] = created }
                }
            }
            self.fetcher = fetcher
            self.offlineResolver = offlineResolver
        }
    }

    private func invalidateLocked() {
        epoch += 1
        dataRevisions.removeAll()
        memory.clear()
        imageTasks.values.forEach { $0.task.cancel() }
        imageTasks.removeAll()
        dataTasks.removeAll()     // network tasks finish but epoch-check before writes
        prefetchTasks.values.forEach { $0.task.cancel() }
        prefetchTasks.removeAll()
        revalidationTasks.values.forEach { $0.task.cancel() }
        revalidationTasks.removeAll()
    }

    func clearMemoryAndInFlight() {
        locked { invalidateLocked() }
    }

    /// Synchronously make the active disk generation cold, returning the
    /// actor that must physically delete it. The generation check makes the
    /// clear immediate for readers/writers even while deletion is queued.
    private func prepareDiskClear() -> ImageDiskCache? {
        locked {
            invalidateLocked()
            guard let scope else { return nil }
            let next = (diskMutationGenerations[scope] ?? 0) + 1
            diskMutationGenerations[scope] = next
            return diskCache
        }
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
        return shouldRevalidateMemory(entry)
    }

    func load(_ request: ImageRequest) async -> UIImage? {
        await load(request, priority: 0)
    }

    private func load(_ request: ImageRequest, priority: Int) async -> UIImage? {
        if let hit = memory.entry(forKey: request.cacheKey, purpose: request.purpose) {
            guard shouldRevalidateMemory(hit) else { return hit.image }
            return await loadMemoryHitWithRevalidation(
                request, entry: hit, priority: priority)
        }
        let task = imageTask(for: request, priority: priority)
        return await task.value
    }

    private func shouldRevalidateMemory(_ entry: ImageMemoryEntry) -> Bool {
        guard entry.etag != nil, let fetchedAt = entry.fetchedAt else { return false }
        return Date().timeIntervalSince(fetchedAt) >= revalidateAfter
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
            return await decodeAndStore(
                request,
                payload: ImageDataPayload(
                    data: data,
                    revision: revision,
                    cacheBacked: true,
                    etag: newETag,
                    fetchedAt: Date()),
                priority: priority,
                epoch: ticket)
        }
    }

    /// Atomic check-or-insert for decoded-image tasks. Keeping the lock use in
    /// a synchronous helper avoids blocking async execution while preserving
    /// single-flight behavior.
    private func imageTask(for request: ImageRequest,
                           priority: Int) -> Task<UIImage?, Never> {
        locked {
            if let existing = imageTasks[request.cacheKey] {
                return existing.task
            }
            let id = UUID()
            let ticket = epoch
            let task = Task<UIImage?, Never> {
                let result = await self.performLoad(
                    request, priority: priority, epoch: ticket)
                self.finishImageTask(key: request.cacheKey, id: id)
                return result
            }
            imageTasks[request.cacheKey] = (id, task)
            return task
        }
    }

    private func finishImageTask(key: String, id: UUID) {
        locked {
            if imageTasks[key]?.id == id { imageTasks.removeValue(forKey: key) }
        }
    }

    private func performLoad(_ request: ImageRequest,
                             priority: Int,
                             epoch ticket: Int) async -> UIImage? {
        guard let payload = await data(
            for: request, priority: priority, epoch: ticket),
              currentEpoch() == ticket,
              !Task.isCancelled else { return nil }
        return await decodeAndStore(
            request,
            payload: payload,
            priority: priority,
            epoch: ticket)
    }

    /// Decode compressed bytes off the main thread and store the prepared
    /// image only when its byte revision is still current. The revision check
    /// and memory insertion are one pipeline-lock critical section so a
    /// revalidation cannot remove the old rendition and then be overwritten
    /// by a slower decode of those same old bytes.
    private func decodeAndStore(_ request: ImageRequest,
                                payload: ImageDataPayload,
                                priority: Int,
                                epoch ticket: Int) async -> UIImage? {
        guard let raw = UIImage(data: payload.data, scale: 1) else {
            await evictUndecodableBytes(for: request, payload: payload)
            return nil
        }

        let prepared = await withDecodePermit(priority: priority) {
            await raw.byPreparingForDisplay()
        }
        guard let prepared,
              currentEpoch() == ticket,
              !Task.isCancelled else { return nil }
        _ = locked {
            guard (dataRevisions[request.url.absoluteString] ?? 0) == payload.revision
            else { return false }
            memory.set(
                prepared,
                forKey: request.cacheKey,
                url: request.url,
                purpose: request.purpose,
                etag: payload.etag,
                fetchedAt: payload.fetchedAt)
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
        _ = await data(for: request, priority: 1, epoch: currentEpoch())
    }

    private func data(for request: ImageRequest,
                      priority: Int,
                      epoch ticket: Int) async -> ImageDataPayload? {
        let urlKey = request.url.absoluteString
        if let resolver = locked({ offlineResolver }),
           let local = resolver(request.url) {
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: local)
            }.value
            guard let data else { return nil }
            return ImageDataPayload(data: data, revision: currentRevision(for: request.url))
        }

        let task = dataTask(
            for: request, key: urlKey, priority: priority, epoch: ticket)
        return await task.value
    }


    /// Atomic check-or-insert for compressed-byte tasks keyed by URL. Separate
    /// decoded renditions can therefore share one network/disk fetch.
    private func dataTask(for request: ImageRequest,
                          key urlKey: String,
                          priority: Int,
                          epoch ticket: Int) -> Task<ImageDataPayload?, Never> {
        locked {
            if let existing = dataTasks[urlKey] {
                return existing.task
            }
            let id = UUID()
            let task = Task<ImageDataPayload?, Never> {
                let result = await self.performData(
                    request, priority: priority, epoch: ticket)
                self.finishDataTask(key: urlKey, id: id)
                return result
            }
            dataTasks[urlKey] = (id, task)
            return task
        }
    }

    private func finishDataTask(key: String, id: UUID) {
        locked {
            if dataTasks[key]?.id == id { dataTasks.removeValue(forKey: key) }
        }
    }

    private func performData(_ request: ImageRequest,
                             priority: Int,
                             epoch ticket: Int) async -> ImageDataPayload? {
        let urlKey = request.url.absoluteString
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

        return await withNetworkPermit(priority: priority) {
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

            guard currentEpoch() == ticket,
                  !Task.isCancelled,
                  let fetcher = locked({ fetcher }) else { return nil }
            do {
                let result = try await fetcher(request.url, nil)
                guard currentEpoch() == ticket, !Task.isCancelled else { return nil }
                switch result {
                case .data(let data, let etag):
                    // Disk persistence is an optimization. A full/broken cache
                    // directory must never turn otherwise valid network bytes
                    // into an image-load failure.
                    try? await disk?.store(
                        data, etag: etag, forKey: urlKey,
                        expectedGeneration: diskGeneration)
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
    }



    /// Decode preparation has its own serial gate. Network parallelism must
    /// not translate into unbounded simultaneous bitmap allocations.
    private func withDecodePermit<T>(priority: Int,
                                     _ operation: () async -> T) async -> T {
        await decodeGate.acquire(priority: priority)
        let result = await operation()
        await decodeGate.release()
        return result
    }

    /// Serialize network work through the priority gate and release the permit
    /// in-order even when the operation contains multiple suspension points.
    private func withNetworkPermit<T>(priority: Int,
                                      _ operation: () async -> T) async -> T {
        await networkGate.acquire(priority: priority)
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
        await withNetworkPermit(priority: 2) {
            guard currentEpoch() == ticket,
                  !Task.isCancelled,
                  let fetcher = locked({ fetcher }) else { return .failed }
            do {
                let result = try await fetcher(url, etag)
                guard currentEpoch() == ticket, !Task.isCancelled else { return .failed }
                switch result {
                case .notModified:
                    await disk?.markValidated(
                        forKey: key, expectedGeneration: diskGeneration)
                    memory.markValidated(forURL: url, at: Date())
                    return .notModified
                case .data(let data, let newETag):
                    try? await disk?.store(
                        data, etag: newETag, forKey: key,
                        expectedGeneration: diskGeneration)
                    let revision = bumpRevisionAndRemoveMemory(for: url)
                    return .changed(data, etag: newETag, revision: revision)
                }
            } catch {
                // Validation failure never invalidates the usable cached bytes.
                return .failed
            }
        }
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
        let generation = locked {
            let next = (prefetchGenerations[namespace] ?? 0) + 1
            prefetchGenerations[namespace] = next
            prefetchTasks[namespace]?.task.cancel()
            return next
        }
        let ticket = currentEpoch()
        let priority = decode ? 1 : 3
        let task = Task<Void, Never> {
            for request in requests {
                if Task.isCancelled { break }
                guard self.prefetchGeneration(for: namespace) == generation else { break }
                if decode {
                    _ = await self.load(request, priority: priority)
                } else {
                    _ = await self.data(for: request, priority: priority, epoch: ticket)
                }
                if Task.isCancelled { break }
                guard self.prefetchGeneration(for: namespace) == generation else { break }
            }
            self.finishPrefetch(namespace: namespace, generation: generation)
        }
        locked {
            prefetchTasks[namespace] = (generation, task)
        }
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
