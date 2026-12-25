import CryptoKit
import Foundation
import ImageIO
import UIKit

/// Perf-harness optimized image pipeline: compressed-byte disk cache,
/// in-flight dedup, bounded concurrency, and explicit eager decode. This is
/// deliberately separate from the stock `RemoteImageLoader` path so the two
/// arms can be measured without changing normal launches.
@MainActor
final class OptimizedImageStore {
    static let shared = OptimizedImageStore()

    private final class SharedRequest: @unchecked Sendable {
        let url: URL
        var priority: Int
        var continuations: [UUID: CheckedContinuation<UIImage?, Never>] = [:]
        var task: Task<Void, Never>?
        init(url: URL, priority: Int) {
            self.url = url
            self.priority = priority
        }
    }

    private struct MemoryEntry {
        var image: UIImage
        var bytes: Int
        var lastUse: UInt64
    }

    private var memory: [URL: MemoryEntry] = [:]
    private var pinCounts: [URL: Int] = [:]
    private var memoryBytes = 0
    private var inFlight: [URL: SharedRequest] = [:]
    private var queued: [SharedRequest] = []
    private var active = 0
    private var useClock: UInt64 = 0

    /// Write-behind persistence must not block input→visible rendering, but a
    /// warm-cache seed run still needs a deterministic drain point before the
    /// process is terminated. Track only the number of detached writes; the
    /// drain itself happens after the measured duration boundary.
    private final class DiskWriteTracker: @unchecked Sendable {
        static let shared = DiskWriteTracker()
        private let lock = NSLock()
        private let writeLock = NSLock()
        private var pending = 0

        func begin() {
            lock.lock()
            pending += 1
            lock.unlock()
        }

        func end() {
            lock.lock()
            pending = max(0, pending - 1)
            lock.unlock()
        }

        func synchronizeWrites<T>(_ body: () throws -> T) rethrows -> T {
            writeLock.lock()
            defer { writeLock.unlock() }
            return try body()
        }

        var pendingCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return pending
        }
    }

    private let maxConcurrent = 4
    private let memoryBudget = 384 * 1024 * 1024
    private let diskBudget: Int64 = 512 * 1024 * 1024

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 300
        return URLSession(configuration: config)
    }()

    private init() {}

    func cachedImage(for url: URL) -> UIImage? {
        guard let entry = memory[url] else { return nil }
        useClock += 1
        memory[url]?.lastUse = useClock
        return entry.image
    }

    var residentBytes: Int { memoryBytes }

    /// Queued plus active optimized image requests, including a detached active
    /// generation whose last waiter cancelled it. Exposed only to perf
    /// quiescence gates; the max form is not an exact unique-URL count, but
    /// zero/nonzero is exact enough for quiescence and avoids double-counting
    /// normal active requests.
    var pendingImageRequests: Int { max(inFlight.count, active + queued.count) }

    /// Visible/adjacent views pin their URL while mounted. Pins are tracked
    /// independently of cache insertion so a pin taken before a fetch completes
    /// still protects the eventual memory entry.
    func pin(_ url: URL) {
        pinCounts[url, default: 0] += 1
    }

    func unpin(_ url: URL) {
        guard let count = pinCounts[url] else { return }
        if count <= 1 { pinCounts.removeValue(forKey: url) }
        else { pinCounts[url] = count - 1 }
    }

    func load(_ url: URL, priority: Int) async -> UIImage? {
        if Task.isCancelled { return nil }
        if let hit = cachedImage(for: url) {
            PerfHarness.shared.count("imageMemoryHits")
            return hit
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                register(url: url, priority: priority, waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await OptimizedImageStore.shared.cancelWaiter(url: url, waiterID: waiterID) }
        }
    }

    func prefetch(_ urls: [URL], generation: Int, generationIsCurrent: @escaping @MainActor (Int) -> Bool) {
        Task {
            for (offset, url) in urls.enumerated() {
                guard generationIsCurrent(generation) else { return }
                _ = await load(url, priority: offset < 8 ? 30 : 20)
            }
        }
    }

    private func register(url: URL, priority: Int, waiterID: UUID,
                          continuation: CheckedContinuation<UIImage?, Never>) {
        if let hit = cachedImage(for: url) {
            PerfHarness.shared.count("imageMemoryHits")
            continuation.resume(returning: hit)
            return
        }
        let request: SharedRequest
        if let existing = inFlight[url] {
            request = existing
            request.priority = max(request.priority, priority)
        } else {
            request = SharedRequest(url: url, priority: priority)
            inFlight[url] = request
            queued.append(request)
        }
        request.continuations[waiterID] = continuation
        pump()
    }

    private func cancelWaiter(url: URL, waiterID: UUID) {
        guard let request = inFlight[url], let continuation = request.continuations.removeValue(forKey: waiterID)
        else { return }
        continuation.resume(returning: nil)
        if request.continuations.isEmpty {
            if let task = request.task {
                // Once cancelled, this request generation is unrecoverable even
                // if the URL becomes visible again before URLSession notices.
                // Detach it so re-entry starts a fresh request; complete()
                // removes only the exact generation it finished.
                inFlight.removeValue(forKey: url)
                task.cancel()
            } else {
                // A still-queued request has no URLSession task to cancel yet.
                // Remove it outright so scrolling away cannot create orphaned
                // network/decode work with zero waiters.
                queued.removeAll { $0 === request }
                inFlight.removeValue(forKey: url)
                PerfHarness.shared.count("cancelledRequests")
            }
        }
    }

    private func pump() {
        while active < maxConcurrent, !queued.isEmpty {
            var bestIndex = 0
            for index in queued.indices where queued[index].priority > queued[bestIndex].priority {
                bestIndex = index
            }
            let next = queued.remove(at: bestIndex)
            active += 1
            next.task = Task.detached { [weak self] in
                let image = await Self.perform(url: next.url)
                await self?.complete(request: next, image: image)
            }
        }
    }

    private func complete(request: SharedRequest, image: UIImage?) {
        active = max(0, active - 1)
        if inFlight[request.url] === request {
            inFlight.removeValue(forKey: request.url)
        }
        if let image {
            insertMemory(url: request.url, image: image)
        }
        let continuations = request.continuations.values
        request.continuations.removeAll()
        if continuations.isEmpty && image != nil {
            PerfHarness.shared.count("orphanedDecodes")
        }
        for continuation in continuations {
            continuation.resume(returning: image)
        }
        pump()
    }

    private func insertMemory(url: URL, image: UIImage) {
        let cost = Int(image.size.width * image.scale) * Int(image.size.height * image.scale) * 4
        useClock += 1
        if let old = memory.removeValue(forKey: url) { memoryBytes -= old.bytes }
        memory[url] = MemoryEntry(image: image, bytes: cost, lastUse: useClock)
        memoryBytes += cost
        PerfHarness.shared.count("imageBytesBound", amount: Double(cost))
        while memoryBytes > memoryBudget {
            let victim = memory
                .filter { (pinCounts[$0.key] ?? 0) == 0 }
                .min(by: { $0.value.lastUse < $1.value.lastUse })?.key
            guard let victim else {
                PerfHarness.shared.count("pinBlockedEvictions")
                break
            }
            if let old = memory.removeValue(forKey: victim) {
                memoryBytes -= old.bytes
                PerfHarness.shared.count("textureEvictions")
            }
        }
    }

    // MARK: - disk + decode (off-main)

    private nonisolated static func perform(url: URL) async -> UIImage? {
        let harness = PerfHarness.shared
        if let data = readDisk(url: url) {
            harness.count("imageDiskHits")
            return decode(data: data)
        }
        do {
            let started = Date()
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            // Unity receives the same decorative dummy Bearer header from its
            // harness launch arguments. TEST_MODE accepts any token; the header
            // exists so optimized traffic has the same shape as stock traffic,
            // not to implement auth in the measurement pipeline.
            if let token = PerfHarness.argValue("testToken"), !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                harness.count("networkFailures")
                return nil
            }
            harness.count("imageNetworkBytes", amount: Double(data.count))
            harness.count("networkImageLoadMsTotal", amount: Date().timeIntervalSince(started) * 1000)
            // Cache persistence is write-behind, not part of input→visible
            // latency. Unity's optimized pipeline uses the same policy; making
            // the display path wait for compressed-byte commit would measure
            // an avoidable implementation mistake rather than renderer cost.
            DiskWriteTracker.shared.begin()
            Task.detached(priority: .utility) {
                defer { DiskWriteTracker.shared.end() }
                writeDisk(url: url, data: data)
            }
            return decode(data: data)
        } catch {
            harness.count(error is CancellationError || (error as? URLError)?.code == .cancelled
                          ? "cancelledRequests" : "networkFailures")
            return nil
        }
    }

    /// Detached compressed-cache commits still in flight. Unlike request
    /// quiescence this is not on the display critical path, but causal counter
    /// windows must wait for it: a write spawned by startup/priming traffic
    /// must not finish after the measured baseline and have its write time or
    /// eviction counted as measured-scroll work.
    nonisolated static var pendingDiskWriteCount: Int {
        DiskWriteTracker.shared.pendingCount
    }

    /// Warm-seed/artifact-finalization helper. Write-behind persistence is
    /// intentionally detached from input latency, but cache-state setup must
    /// not depend on whether process termination wins the race against it.
    /// Draining only the writes present at one instant is still racy: an
    /// in-flight response can land afterwards and spawn another write. Require
    /// requests and writes to be simultaneously stable before upload.
    nonisolated static func drainDiskWrites(timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        var stableMs = 0.0
        while Date() < deadline {
            let writes = DiskWriteTracker.shared.pendingCount
            let requests = await shared.pendingImageRequests
            if writes == 0 && requests == 0 {
                stableMs += 10
                if stableMs >= 100 { return }
            } else {
                stableMs = 0
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        PerfHarness.shared.count("diskWriteDrainTimeouts")
    }

    private nonisolated static func decode(data: Data) -> UIImage? {
        // ImageIO single-pass thumbnail decode. The previous implementation
        // (UIImage(data:) then redraw through UIGraphicsImageRenderer at full
        // size) rasterized twice and dropped EXIF orientation; a best-native
        // pipeline decodes once, off-main, with orientation baked in. The
        // rendition bytes are already server-right-sized for their display
        // purpose, so no additional downscale is applied — MaxPixelSize is set
        // to the source's own longest side, which selects the efficient
        // decode path without reducing pixels below the rendition contract.
        let started = Date()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            PerfHarness.shared.count("imageDecodeFailures")
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            PerfHarness.shared.count("imageDecodeFailures")
            return nil
        }
        PerfHarness.shared.count("swiftuiDecodeMsTotal", amount: Date().timeIntervalSince(started) * 1000)
        return UIImage(cgImage: cg, scale: 1, orientation: .up)
    }

    private nonisolated static var diskRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("bookq-optimized-imgcache", isDirectory: true)
    }

    /// Number of compressed entries already present when the process starts.
    /// Within-run disk hits are legitimate (a cold browse pass can populate and
    /// then reuse its own cache), so cache-state validation needs this initial
    /// occupancy counter rather than the hit count itself. This probe does not
    /// create the cache directory.
    nonisolated static func persistedEntryCount() -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskRoot, includingPropertiesForKeys: nil) else { return 0 }
        return files.filter { $0.pathExtension == "bin" }.count
    }

    /// Cold-equivalence primitive replacing fresh-install cache control.
    /// Per-cell uninstall is not viable on physical devices because iOS
    /// resets the one-time Local Network permission along with the container,
    /// which would demand a manual prompt tap for every matrix cell. Entries
    /// are write-behind, so deletion is best-effort racing at worst a
    /// trailing write — acceptable because the next boot re-clears.
    nonisolated static func clearPersistedEntries() {
        try? FileManager.default.removeItem(at: diskRoot)
    }

    private nonisolated static var diskKey: String {
        if let existing = UserDefaults.standard.string(forKey: "PerfOptimizedDiskKey") { return existing }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: "PerfOptimizedDiskKey")
        return created
    }

    private nonisolated static func diskPaths(url: URL) -> (bin: URL, urlFile: URL) {
        let digest = SHA256.hash(data: Data((diskKey + "\n" + url.absoluteString).utf8))
        let key = digest.map { String(format: "%02x", $0) }.joined()
        return (diskRoot.appendingPathComponent(key + ".bin"),
                diskRoot.appendingPathComponent(key + ".url"))
    }

    private nonisolated static func readDisk(url: URL) -> Data? {
        let paths = diskPaths(url: url)
        guard let expected = try? String(contentsOf: paths.urlFile),
              let data = try? Data(contentsOf: paths.bin) else { return nil }
        guard expected == url.absoluteString else {
            PerfHarness.shared.count("diskKeyCollisions")
            return nil
        }
        // Pruning is LRU, not FIFO: a disk hit renews the entry's recency.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: paths.bin.path)
        return data
    }

    private nonisolated static func writeDisk(url: URL, data: Data) {
        let started = Date()
        do {
            try FileManager.default.createDirectory(at: diskRoot, withIntermediateDirectories: true)
            let paths = diskPaths(url: url)
            // Concurrent re-fetches of the same URL can happen after an
            // abort/re-entry. A fixed tmp name would make those write-behind
            // tasks delete or move each other's partial file.
            let tmp = paths.bin.appendingPathExtension(UUID().uuidString)
            // Concurrent write-behind tasks are deliberate, but replacement of
            // one destination key must not interleave another generation's
            // exists/remove/move probes. Reuse the tracker lock as a short
            // process-local critical section; this is cache persistence only,
            // never the input→visible path.
            try DiskWriteTracker.shared.synchronizeWrites {
                try data.write(to: tmp, options: .atomic)
                if FileManager.default.fileExists(atPath: paths.bin.path) {
                    try FileManager.default.removeItem(at: paths.bin)
                }
                try FileManager.default.moveItem(at: tmp, to: paths.bin)
                try url.absoluteString.write(to: paths.urlFile, atomically: true, encoding: .utf8)
                pruneDisk()
            }
        } catch {
            PerfHarness.shared.count("diskWriteFailures")
            // Cache writes are best-effort by design.
        }
        PerfHarness.shared.count("diskWriteMsTotal", amount: Date().timeIntervalSince(started) * 1000)
    }

    private nonisolated static func pruneDisk() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskRoot, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var total: Int64 = 0
        var entries: [(url: URL, size: Int64, date: Date)] = []
        for file in files where file.pathExtension == "bin" {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((file, size, values?.contentModificationDate ?? .distantPast))
        }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            guard total > sharedDiskBudget else { break }
            try? FileManager.default.removeItem(at: entry.url)
            try? FileManager.default.removeItem(at: entry.url.deletingPathExtension().appendingPathExtension("url"))
            total -= entry.size
            PerfHarness.shared.count("diskEvictions")
        }
    }

    private nonisolated static var sharedDiskBudget: Int64 { 512 * 1024 * 1024 }
}
