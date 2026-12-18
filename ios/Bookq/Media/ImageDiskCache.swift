import CryptoKit
import Foundation

struct DiskImageEntry: Sendable, Equatable {
    var data: Data
    var etag: String?
    var fetchedAt: Date
    var accessedAt: Date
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

    private var clearingMarkerURL: URL {
        root.deletingLastPathComponent()
            .appendingPathComponent(".\(root.lastPathComponent).clearing")
    }

    init(root: URL,
         capacityBytes: Int64 = 1_000_000_000,
         fileManager: FileManager = .default) {
        self.root = root
        self.capacityBytes = capacityBytes
        self.fileManager = fileManager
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
    private func recoverInterruptedClearIfNeeded() {
        guard fileManager.fileExists(atPath: clearingMarkerURL.path) else { return }
        try? removeAll()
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

    func store(_ data: Data, etag: String?, forKey key: String,
               expectedGeneration: Int? = nil) throws {
        guard expectedGeneration == nil || expectedGeneration == mutationGeneration else { return }
        recoverInterruptedClearIfNeeded()
        guard !interruptedClearActive else { return }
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
        if trimScheduled {
            // The in-flight trim scans the directory; record bytes written
            // after its snapshot so finishTrim can reschedule if still over.
            bytesWrittenDuringTrim += newBytes
        } else {
            if let current = approximateTotalBytes {
                approximateTotalBytes = current + newBytes
            } else {
                // totalImageBytes() runs after the write, so it already
                // includes the new file. Do not add data.count again.
                approximateTotalBytes = totalImageBytes()
            }
            if (approximateTotalBytes ?? 0) > capacityBytes {
                scheduleTrim()
            }
        }
    }

    /// Wait for the currently scheduled background trim (if any) to finish.
    /// Test/diagnostic hook; production callers never block on trimming.
    func waitForPendingTrim() async {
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
        let root = self.root
        let capacity = self.capacityBytes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let remaining = Self.trim(root: root, limit: capacity)
            Task { await self?.finishTrim(remaining: remaining) }
        }
    }

    private func finishTrim(remaining: Int64?) {
        trimScheduled = false
        let carried = bytesWrittenDuringTrim
        bytesWrittenDuringTrim = 0
        approximateTotalBytes = remaining.map { $0 + carried }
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

    private func totalImageBytes() -> Int64 {
        guard let files = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        return files.reduce(0) { total, url in
            guard url.pathExtension == "img" else { return total }
            return total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// Off-actor LRU trim. Only `.img` file sizes and modification dates are
    /// inspected; JSON metadata is not read (nor needed) on the trim path.
    /// Returns the remaining payload bytes after trimming (nil if the
    /// directory could not be read), so the actor can update its estimate
    /// without another directory scan.
    @discardableResult
    private static func trim(root: URL, limit: Int64,
                             targetFraction: Double = 0.8) -> Int64? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return nil }

        struct Row {
            var dataURL: URL
            var metaURL: URL
            var bytes: Int64
            var accessed: Date
        }

        var rows: [Row] = []
        var total: Int64 = 0
        for url in files where url.pathExtension == "img" {
            let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
            let bytes = Int64(values?.fileSize ?? 0)
            rows.append(Row(
                dataURL: url,
                metaURL: url.deletingPathExtension().appendingPathExtension("json"),
                bytes: bytes,
                accessed: values?.contentModificationDate ?? .distantPast))
            total += bytes
        }
        guard total > limit else { return total }
        rows.sort { $0.accessed < $1.accessed }
        let target = Int64(Double(limit) * targetFraction)
        for row in rows where total > target {
            try? fm.removeItem(at: row.dataURL)
            try? fm.removeItem(at: row.metaURL)
            total -= row.bytes
        }
        return total
    }

    /// Bound total compressed bytes across every server/account scope below
    /// `root` (used when a new scope is opened). Entries are evicted oldest-
    /// first by payload modification date; only `.img` size/date and sibling
    /// `.json` paths are consulted, so no metadata parsing occurs.
    static func trimGlobal(root: URL, limitBytes: Int64,
                           targetFraction: Double = 0.8) {
        let fm = FileManager.default
        guard let scopeDirs = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return }
        struct Row {
            var dataURL: URL
            var metaURL: URL
            var bytes: Int64
            var accessed: Date
        }
        var rows: [Row] = []
        var total: Int64 = 0
        for scope in scopeDirs {
            guard (try? scope.resourceValues(
                forKeys: [.isDirectoryKey]).isDirectory) == true,
                let files = try? fm.contentsOfDirectory(
                    at: scope,
                    includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]) else { continue }
            for url in files where url.pathExtension == "img" {
                let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey])
                let bytes = Int64(values?.fileSize ?? 0)
                rows.append(Row(
                    dataURL: url,
                    metaURL: url.deletingPathExtension().appendingPathExtension("json"),
                    bytes: bytes,
                    accessed: values?.contentModificationDate ?? .distantPast))
                total += bytes
            }
        }
        guard total > limitBytes else { return }
        rows.sort { $0.accessed < $1.accessed }
        let target = Int64(Double(limitBytes) * targetFraction)
        for row in rows where total > target {
            try? fm.removeItem(at: row.dataURL)
            try? fm.removeItem(at: row.metaURL)
            total -= row.bytes
        }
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
        try fileManager.createDirectory(
            at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: clearingMarkerURL, options: .atomic)
        try removeAll()
    }

}
