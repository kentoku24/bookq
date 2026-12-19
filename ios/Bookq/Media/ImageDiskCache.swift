import CryptoKit
import Foundation

struct DiskImageEntry: Sendable, Equatable {
    var data: Data
    var etag: String?
    var fetchedAt: Date
    var accessedAt: Date
}

/// Cancellation flag shared between the actor and an off-actor trim. A clear
/// flips it so a trim that sampled the old directory stops deleting files
/// (which may already have been rewritten under the same paths).
private final class ImageDiskTrimToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Bounded compressed-byte media cache. Files live below one scoped root;
/// actors serialize metadata updates and keep file I/O off the main thread.
actor ImageDiskCache {
    private struct Metadata: Codable {
        var schema: Int
        var etag: String?
        var fetchedAt: TimeInterval
        var accessedAt: TimeInterval
        var byteCount: Int
    }

    private let root: URL
    private let capacityBytes: Int64
    private let fileManager: FileManager
    private(set) var mutationGeneration = 0
    private var trimScheduled = false
    private var approximateTotalBytes: Int64?
    private var bytesWrittenDuringTrim: Int64 = 0
    private var trimWaiters: [CheckedContinuation<Void, Never>] = []
    private var initialEstimatePending = true
    private var writesDuringInitialEstimate: [URL: Int64] = [:]
    private var initialEstimateWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeTrimToken: ImageDiskTrimToken?
    private let initialScanHookForTesting: (@Sendable () async -> Void)?
    private let trimSnapshotHookForTesting: (@Sendable () async -> Void)?

    private var clearingMarkerURL: URL {
        root.deletingLastPathComponent()
            .appendingPathComponent(".\(root.lastPathComponent).clearing")
    }

    init(root: URL,
         capacityBytes: Int64 = 1_000_000_000,
         fileManager: FileManager = .default,
         initialScanHookForTesting: (@Sendable () async -> Void)? = nil,
         trimSnapshotHookForTesting: (@Sendable () async -> Void)? = nil) {
        self.root = root
        self.capacityBytes = capacityBytes
        self.fileManager = fileManager
        self.initialScanHookForTesting = initialScanHookForTesting
        self.trimSnapshotHookForTesting = trimSnapshotHookForTesting
        // Measure an existing directory off the actor. The first store after
        // launch/scope creation must not block the network permit on a
        // synchronous directory walk of thousands of files.
        let root = self.root
        let scanHook = self.initialScanHookForTesting
        Task.detached(priority: .utility) { [weak self] in
            if let scanHook { await scanHook() }
            let sizes = Self.scanImageSizes(root: root)
            await self?.finishInitialEstimate(sizes)
        }
    }

    private func baseName(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func dataURL(for key: String) -> URL {
        root.appendingPathComponent(baseName(for: key) + ".img")
    }

    private func metadataURL(for key: String) -> URL {
        root.appendingPathComponent(baseName(for: key) + ".json")
    }

    private func readMetadata(_ url: URL) -> Metadata? {
        guard let data = try? Data(contentsOf: url),
              let meta = try? JSONDecoder().decode(Metadata.self, from: data),
              meta.schema == 1 else { return nil }
        return meta
    }

    private func writeMetadata(_ meta: Metadata, to url: URL) throws {
        let data = try JSONEncoder().encode(meta)
        try data.write(to: url, options: .atomic)
    }

    /// If the process died between writing the clear marker and finishing
    /// directory removal, complete that removal inside the actor before any
    /// read/write. The marker is tiny and is written before deletion starts,
    /// so an interrupted clear cannot resurrect stale bytes on next launch.
    /// Reset every estimate/trim bookkeeping item that a clear invalidates.
    /// Used both by an explicit clear and by recovery of a clear interrupted
    /// in a previous process.
    private func resetForClearState() {
        activeTrimToken?.cancel()
        bytesWrittenDuringTrim = 0
        approximateTotalBytes = 0
        if initialEstimatePending {
            // A scan launched in init may have sampled files that the clear
            // was supposed to remove. Start fresh instead.
            initialEstimatePending = false
            writesDuringInitialEstimate.removeAll()
            let waiters = initialEstimateWaiters
            initialEstimateWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private func recoverInterruptedClearIfNeeded() {
        guard fileManager.fileExists(atPath: clearingMarkerURL.path) else { return }
        try? removeAll()
        resetForClearState()
    }

    private var interruptedClearActive: Bool {
        fileManager.fileExists(atPath: clearingMarkerURL.path)
    }

    func entry(forKey key: String) -> DiskImageEntry? {
        recoverInterruptedClearIfNeeded()
        guard !interruptedClearActive else { return nil }
        let dataURL = dataURL(for: key)
        let metaURL = metadataURL(for: key)
        guard let meta = readMetadata(metaURL),
              let data = try? Data(contentsOf: dataURL),
              meta.byteCount == data.count else { return nil }

        // Touch the payload's modification date (a cheap metadata syscall)
        // instead of rewriting the JSON metadata on every read. Background
        // trim uses this date for LRU ordering, avoiding hot-path JSON I/O.
        let now = Date()
        try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: dataURL.path)
        return DiskImageEntry(
            data: data,
            etag: meta.etag,
            fetchedAt: Date(timeIntervalSince1970: meta.fetchedAt),
            accessedAt: now)
    }

    /// Read plus the actor mutation generation that produced it. Pipeline
    /// callers compare this with their synchronous clear generation so bytes
    /// read before a pending clear cannot be used as post-clear cache hits.
    func entryWithMutationGeneration(
        forKey key: String
    ) -> (entry: DiskImageEntry?, generation: Int) {
        (entry(forKey: key), mutationGeneration)
    }

    @discardableResult
    func store(_ data: Data, etag: String?, forKey key: String,
               expectedGeneration: Int? = nil) throws -> Bool {
        guard expectedGeneration == nil || expectedGeneration == mutationGeneration else { return false }
        recoverInterruptedClearIfNeeded()
        guard !interruptedClearActive else { return false }
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: dataURL(for: key), options: .atomic)
        let now = Date().timeIntervalSince1970
        try writeMetadata(Metadata(
            schema: 1,
            etag: etag,
            fetchedAt: now,
            accessedAt: now,
            byteCount: data.count), to: metadataURL(for: key))
        let newBytes = Int64(data.count)
        if initialEstimatePending {
            // The init scan may or may not include this write; remember the
            // latest size per payload URL so the scan result can be
            // reconciled without double counting.
            writesDuringInitialEstimate[dataURL(for: key)] = newBytes
        } else if trimScheduled {
            // The in-flight trim scans the directory; record bytes written
            // after its snapshot so finishTrim can reschedule if still over.
            bytesWrittenDuringTrim += newBytes
        } else {
            approximateTotalBytes = (approximateTotalBytes ?? 0) + newBytes
            if (approximateTotalBytes ?? 0) > capacityBytes {
                scheduleTrim()
            }
        }
        return true
    }

    /// Test/diagnostic seam for the background init scan.
    func waitForInitialEstimate() async {
        guard initialEstimatePending else { return }
        await withCheckedContinuation { initialEstimateWaiters.append($0) }
    }

    private func finishInitialEstimate(_ scanned: [URL: Int64]) {
        guard initialEstimatePending else { return }
        initialEstimatePending = false
        let carried = writesDuringInitialEstimate
        writesDuringInitialEstimate.removeAll()
        var total = scanned.values.reduce(0, +)
        for (url, finalBytes) in carried {
            // The scan may have captured the old size (or the new one); in
            // either case replace its contribution with the latest payload.
            if let scannedBytes = scanned[url] {
                total -= scannedBytes
            }
            total += finalBytes
        }
        approximateTotalBytes = total
        if total > capacityBytes {
            scheduleTrim()
        }
        let waiters = initialEstimateWaiters
        initialEstimateWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Wait for the initial usage scan and then any scheduled background
    /// trim (if any) to finish. Test/diagnostic hook; production callers
    /// never block on trimming.
    func waitForPendingTrim() async {
        if initialEstimatePending {
            await withCheckedContinuation { continuation in
                initialEstimateWaiters.append(continuation)
            }
        }
        guard trimScheduled else { return }
        await withCheckedContinuation { continuation in
            trimWaiters.append(continuation)
        }
    }

    /// Trimming walks the directory and deletes files. It must never block the
    /// store/read path that a visible image is waiting on, so it runs detached
    /// at utility priority; only one trim is in flight per scoped cache.
    private func scheduleTrim() {
        guard !trimScheduled else { return }
        trimScheduled = true
        bytesWrittenDuringTrim = 0
        let token = ImageDiskTrimToken()
        activeTrimToken = token
        let root = self.root
        let capacity = self.capacityBytes
        let snapshotHook = trimSnapshotHookForTesting
        Task.detached(priority: .utility) { [weak self] in
            let snapshot = Self.collectTrimRows(root: root)
            if let snapshotHook { await snapshotHook() }
            let remaining: Int64?
            if let snapshot {
                remaining = Self.evictOldest(
                    rows: snapshot.rows, total: snapshot.total,
                    limit: capacity, targetFraction: 0.8, token: token)
            } else {
                remaining = nil
            }
            await self?.finishTrim(remaining: remaining, token: token)
        }
    }

    private func finishTrim(remaining: Int64?, token: ImageDiskTrimToken) {
        guard activeTrimToken === token else { return }
        activeTrimToken = nil
        trimScheduled = false
        let carried = bytesWrittenDuringTrim
        bytesWrittenDuringTrim = 0
        if token.isCancelled {
            // clear() already reset the estimate; only writes that arrived
            // after it (or while the old trim was still draining) remain.
            approximateTotalBytes = carried
        } else {
            approximateTotalBytes = remaining.map { $0 + carried } ?? carried
        }
        let waiters = trimWaiters
        trimWaiters.removeAll()
        waiters.forEach { $0.resume() }
        // A write that raced with the trim may have pushed us over again.
        // Only reschedule when writes raced; if the trim itself could not
        // delete enough, retrying immediately would spin.
        if carried > 0, (approximateTotalBytes ?? 0) > capacityBytes {
            scheduleTrim()
        }
    }

    private nonisolated static func scanImageSizes(root: URL) -> [URL: Int64] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return [:] }
        var sizes: [URL: Int64] = [:]
        for url in files where url.pathExtension == "img" {
            let bytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            sizes[url] = bytes
        }
        return sizes
    }

    private struct TrimRow {
        var dataURL: URL
        var metaURL: URL
        var bytes: Int64
        var accessed: Date
        var evictable = true
    }

    private static func trimRow(for url: URL) -> TrimRow {
        let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey])
        return TrimRow(
            dataURL: url,
            metaURL: url.deletingPathExtension().appendingPathExtension("json"),
            bytes: Int64(values?.fileSize ?? 0),
            accessed: values?.contentModificationDate ?? .distantPast)
    }

    /// Shared oldest-first eviction loop for scoped and global trims. A failed
    /// deletion is not subtracted from the remaining estimate, and `token`
    /// lets a clear stop a trim that sampled pre-clear files.
    private static func evictOldest(rows: [TrimRow], total: Int64,
                                    limit: Int64, targetFraction: Double,
                                    token: ImageDiskTrimToken? = nil) -> Int64 {
        guard total > limit else { return total }
        let fm = FileManager.default
        let target = Int64(Double(limit) * targetFraction)
        var remaining = total
        for row in rows.sorted(by: { $0.accessed < $1.accessed })
            where remaining > target {
            if token?.isCancelled == true { break }
            guard row.evictable else { continue }
            guard (try? fm.removeItem(at: row.dataURL)) != nil else { continue }
            try? fm.removeItem(at: row.metaURL)
            remaining -= row.bytes
        }
        return remaining
    }

    /// Off-actor LRU trim. Only `.img` file sizes and modification dates are
    /// inspected; JSON metadata is not read (nor needed) on the trim path.
    /// Returns the remaining payload bytes after trimming (nil if the
    /// directory could not be read), so the actor can update its estimate
    /// without another directory scan.
    private static func collectTrimRows(
        root: URL
    ) -> (rows: [TrimRow], total: Int64)? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return nil }
        var rows: [TrimRow] = []
        var total: Int64 = 0
        for url in files where url.pathExtension == "img" {
            let row = trimRow(for: url)
            rows.append(row)
            total += row.bytes
        }
        return (rows, total)
    }

    @discardableResult
    private static func trim(root: URL, limit: Int64,
                             targetFraction: Double = 0.8,
                             token: ImageDiskTrimToken? = nil) -> Int64? {
        guard let snapshot = collectTrimRows(root: root) else { return nil }
        return evictOldest(rows: snapshot.rows, total: snapshot.total,
                           limit: limit, targetFraction: targetFraction,
                           token: token)
    }

    /// Bound total compressed bytes across the inactive server/account
    /// scopes below `root`. Used both when a new scope is opened and after
    /// enough writes for existing scopes to grow past the global cap. The
    /// active scope is excluded because its own 1GB actor trim owns it and
    /// keeps its estimate coherent (and may be cleared concurrently). Entries
    /// are evicted oldest-first by payload modification date; only `.img`
    /// size/date and sibling `.json` paths are consulted, so no metadata
    /// parsing occurs.
    static func trimGlobal(root: URL, limitBytes: Int64,
                           targetFraction: Double = 0.8,
                           excludingScopeDirectory: URL? = nil) {
        let excluded = excludingScopeDirectory?.standardizedFileURL
        let fm = FileManager.default
        guard let scopeDirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return }
        var rows: [TrimRow] = []
        var total: Int64 = 0
        for scope in scopeDirs {
            guard (try? scope.resourceValues(
                forKeys: [.isDirectoryKey]).isDirectory) == true,
                let files = try? fm.contentsOfDirectory(
                    at: scope,
                    includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]) else { continue }
            // Active-scope bytes count toward the global total but are never
            // deleted here; its own actor trim owns them and keeps its
            // estimate coherent with clears.
            let canEvict = excluded == nil
                || scope.standardizedFileURL != excluded
            for url in files where url.pathExtension == "img" {
                var row = trimRow(for: url)
                row.evictable = canEvict
                rows.append(row)
                total += row.bytes
            }
        }
        _ = evictOldest(rows: rows, total: total, limit: limitBytes,
                        targetFraction: targetFraction)
    }

    /// A 304 still proves freshness. Move validation/access time forward so
    /// every browse scroll does not turn into a conditional-request storm.
    func markValidated(forKey key: String, expectedGeneration: Int? = nil) {
        guard expectedGeneration == nil || expectedGeneration == mutationGeneration else { return }
        recoverInterruptedClearIfNeeded()
        guard !interruptedClearActive else { return }
        let metaURL = metadataURL(for: key)
        guard var meta = readMetadata(metaURL) else { return }
        let now = Date().timeIntervalSince1970
        meta.fetchedAt = now
        meta.accessedAt = now
        try? writeMetadata(meta, to: metaURL)
    }

    /// Compressed-byte payload plus metadata size for this scoped cache.
    /// File I/O stays inside the actor, keeping the settings surface off the
    /// main thread while preserving serialization with writes/trims.
    func usageBytes() -> Int64 {
        recoverInterruptedClearIfNeeded()
        guard let files = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        return files.reduce(0) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// Remove one entry only when the on-disk payload is still byte-identical
    /// to the caller's corrupt copy. Decode can race a revalidation that has
    /// already repaired the entry; the byte comparison prevents deleting that
    /// newer valid replacement.
    func remove(forKey key: String, expectedData: Data, expectedGeneration: Int? = nil) {
        guard expectedGeneration == nil || expectedGeneration == mutationGeneration else { return }
        recoverInterruptedClearIfNeeded()
        guard !interruptedClearActive else { return }
        let dataURL = dataURL(for: key)
        guard let current = try? Data(contentsOf: dataURL),
              current == expectedData else { return }
        try? fileManager.removeItem(at: dataURL)
        try? fileManager.removeItem(at: metadataURL(for: key))
    }

    func removeAll() throws {
        if fileManager.fileExists(atPath: root.path) {
            try fileManager.removeItem(at: root)
        }
        if fileManager.fileExists(atPath: clearingMarkerURL.path) {
            try fileManager.removeItem(at: clearingMarkerURL)
        }
    }

    /// Empty this active cache in place. The marker makes an interrupted
    /// deletion recoverable on the next launch; bumping the generation makes
    /// already-enqueued pre-clear writes no-ops once they reach the actor.
    func clear() throws {
        mutationGeneration += 1
        resetForClearState()
        try fileManager.createDirectory(
            at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: clearingMarkerURL, options: .atomic)
        try removeAll()
    }

}
