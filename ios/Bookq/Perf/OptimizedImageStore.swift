import CryptoKit
import Foundation
import UIKit

/// DEBUG-harness optimized image pipeline: compressed-byte disk cache,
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
        while active < maxConcurrent, let next = queued.max(by: { $0.priority < $1.priority }) {
            queued.removeAll { $0 === next }
            active += 1
            next.task = Task.detached { [weak self] in
                let image = await Self.perform(url: next.url)
                await self?.complete(request: next, image: image)
            }
        }
    }

    private func complete(request: SharedRequest, image: UIImage?) {
        active = max(0, active - 1)
        inFlight.removeValue(forKey: request.url)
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
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                harness.count("networkFailures")
                return nil
            }
            harness.count("imageNetworkBytes", amount: Double(data.count))
            harness.count("networkImageLoadMsTotal", amount: Date().timeIntervalSince(started) * 1000)
            writeDisk(url: url, data: data)
            return decode(data: data)
        } catch {
            harness.count(error is CancellationError || (error as? URLError)?.code == .cancelled
                          ? "cancelledRequests" : "networkFailures")
            return nil
        }
    }

    private nonisolated static func decode(data: Data) -> UIImage? {
        guard let image = UIImage(data: data, scale: 1) else {
            PerfHarness.shared.count("imageDecodeFailures")
            return nil
        }
        let started = Date()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        PerfHarness.shared.count("swiftuiDecodeMsTotal", amount: Date().timeIntervalSince(started) * 1000)
        return rendered
    }

    private nonisolated static var diskRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("bookq-optimized-imgcache", isDirectory: true)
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
        guard let expected = try? String(contentsOf: paths.urlFile), expected == url.absoluteString,
              let data = try? Data(contentsOf: paths.bin) else { return nil }
        // Pruning is LRU, not FIFO: a disk hit renews the entry's recency.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: paths.bin.path)
        return data
    }

    private nonisolated static func writeDisk(url: URL, data: Data) {
        let started = Date()
        do {
            try FileManager.default.createDirectory(at: diskRoot, withIntermediateDirectories: true)
            let paths = diskPaths(url: url)
            let tmp = paths.bin.appendingPathExtension("tmp")
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: paths.bin.path) {
                try FileManager.default.removeItem(at: paths.bin)
            }
            try FileManager.default.moveItem(at: tmp, to: paths.bin)
            try url.absoluteString.write(to: paths.urlFile, atomically: true, encoding: .utf8)
            pruneDisk()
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
