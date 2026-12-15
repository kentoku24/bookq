import CryptoKit
import Foundation
import UIKit

private struct ImageDataPayload: Sendable {
    var data: Data
    var revision: Int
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
    private var measurementDiskEpoch = 0
    private var diskCache: ImageDiskCache?
    private var fetcher: Fetcher?
    private var offlineResolver: OfflineResolver?
    private var epoch = 0
    private var dataRevisions: [String: Int] = [:]
    private var dataTasks: [String: (id: UUID, task: Task<ImageDataPayload?, Never>)] = [:]
    private var imageTasks: [String: (id: UUID, task: Task<UIImage?, Never>)] = [:]
    private var prefetchGenerations: [String: Int] = [:]
    private var prefetchTasks: [String: (generation: Int, task: Task<Void, Never>)] = [:]
    private var revalidating: Set<String> = []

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

    private static func effectiveDiskScope(_ scope: String,
                                           measurementEpoch: Int) -> String {
        measurementEpoch == 0 ? scope : "\(scope)#measurement-\(measurementEpoch)"
    }

    private func makeDiskCache(effectiveScope: String) -> ImageDiskCache? {
        diskRoot.map {
            ImageDiskCache(
                root: $0.appendingPathComponent(
                    Self.scopedDirectoryName(effectiveScope), isDirectory: true),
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
                measurementDiskEpoch = 0
            }
            let effectiveScope = Self.effectiveDiskScope(
                scope, measurementEpoch: measurementDiskEpoch)
            if diskScope != effectiveScope {
                diskScope = effectiveScope
                diskCache = makeDiskCache(effectiveScope: effectiveScope)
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
        revalidating.removeAll()
    }

    func clearMemoryAndInFlight() {
        locked { invalidateLocked() }
    }

    /// Cold-cache escape hatch for measurement/manual diagnostics. Normal
    /// clear() deliberately preserves warm scoped disk bytes; this variant
    /// synchronously switches future lookups to a fresh namespace, then
    /// closes/deletes the retired namespace in the background. Measurement
    /// correctness therefore never depends on deletion timing.
    func clearMemoryInFlightAndScopedDisk() {
        let retired = locked { () -> ImageDiskCache? in
            invalidateLocked()
            measurementDiskEpoch += 1
            guard let scope else { return nil }
            let effectiveScope = Self.effectiveDiskScope(
                scope, measurementEpoch: measurementDiskEpoch)
            let old = diskCache
            diskScope = effectiveScope
            diskCache = makeDiskCache(effectiveScope: effectiveScope)
            return old
        }
        if let retired {
            Task { try? await retired.closeAndRemoveAll() }
        }
    }

    func cachedImage(for request: ImageRequest) -> UIImage? {
        memory.image(forKey: request.cacheKey, purpose: request.purpose)
    }

    func load(_ request: ImageRequest) async -> UIImage? {
        await load(request, priority: 0)
    }

    private func load(_ request: ImageRequest, priority: Int) async -> UIImage? {
        if let hit = cachedImage(for: request) { return hit }
        let task = imageTask(for: request, priority: priority)
        return await task.value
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
              !Task.isCancelled,
              let raw = UIImage(data: payload.data, scale: 1) else { return nil }

        let prepared = await withDecodePermit(priority: priority) {
            await raw.byPreparingForDisplay()
        }
        guard let prepared,
              currentEpoch() == ticket,
              !Task.isCancelled else { return nil }
        // Stale-while-revalidate: a disk hit must remain usable even if the
        // conditional request lands while decoding. The caller receives the
        // old representation immediately, but only a still-current revision
        // may enter memory; changed bytes will be decoded by the next load.
        if currentRevision(for: request.url) == payload.revision {
            memory.set(prepared, forKey: request.cacheKey,
                       url: request.url, purpose: request.purpose)
        }
        return prepared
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
        let disk = locked { diskCache }
        if let entry = await disk?.entry(forKey: urlKey) {
            scheduleRevalidationIfNeeded(
                for: request.url, key: urlKey, entry: entry,
                disk: disk, epoch: ticket)
            return ImageDataPayload(
                data: entry.data, revision: currentRevision(for: request.url))
        }

        return await withNetworkPermit(priority: priority) {
            // A queued request can be satisfied by another fetch while waiting.
            if let entry = await disk?.entry(forKey: urlKey) {
                scheduleRevalidationIfNeeded(
                    for: request.url, key: urlKey, entry: entry,
                    disk: disk, epoch: ticket)
                return ImageDataPayload(
                    data: entry.data, revision: currentRevision(for: request.url))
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
                    try? await disk?.store(data, etag: etag, forKey: urlKey)
                    let revision = bumpRevision(for: request.url)
                    return ImageDataPayload(data: data, revision: revision)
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
                                              epoch ticket: Int) {
        guard let etag = entry.etag,
              Date().timeIntervalSince(entry.fetchedAt) >= revalidateAfter else { return }
        let shouldStart = locked {
            if revalidating.contains(key) { return false }
            revalidating.insert(key)
            return true
        }
        guard shouldStart else { return }
        Task {
            await self.revalidate(
                url: url, key: key, etag: etag, disk: disk, epoch: ticket)
            self.finishRevalidation(key: key)
        }
    }

    private func revalidate(url: URL,
                            key: String,
                            etag: String,
                            disk: ImageDiskCache?,
                            epoch ticket: Int) async {
        await withNetworkPermit(priority: 2) {
            guard currentEpoch() == ticket,
                  let fetcher = locked({ fetcher }) else { return }
            do {
                let result = try await fetcher(url, etag)
                guard currentEpoch() == ticket else { return }
                switch result {
                case .notModified:
                    await disk?.markValidated(forKey: key)
                case .data(let data, let newETag):
                    try? await disk?.store(data, etag: newETag, forKey: key)
                    _ = bumpRevision(for: url)
                    memory.removeAll(forURL: url)
                }
            } catch {
                // Validation failure never invalidates the usable cached bytes.
            }
        }
    }

    private func finishRevalidation(key: String) {
        locked { revalidating.remove(key) }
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
}
