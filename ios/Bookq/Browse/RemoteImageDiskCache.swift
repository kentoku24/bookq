import CryptoKit
import Foundation

/// Persistent compressed-byte cache for remote images.
///
/// - Lives under `Caches/BookqImageCache` (excluded from backup by the OS
///   cache directory contract; can be evicted by the system).
/// - Partitioned by an opaque scope string (server + account) and keyed
///   by the full request URL, so account/server switches cannot read each
///   other's bytes.
/// - Stores network bytes only; decoding still runs off-main per rendition.
/// - Writes never block the loading path: reads go through the caller's
///   detached file decode, and writes are fired from a detached task.
/// - Trim runs asynchronously every N writes with a global LRU cap and
///   walks metadata only (no JSON sidecars to parse).
private final class DiskClearGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func increment() {
        lock.lock()
        generation += 1
        lock.unlock()
    }
}

actor RemoteImageDiskCache {
    static let shared = RemoteImageDiskCache()

    nonisolated let root: URL
    private let byteLimit: Int64
    private let trimInterval: Int
    private var writesSinceTrim = 0
    private var trimInProgress = false
    private var trimTask: Task<Void, Never>?
    /// Test seam: pauses a trim before it deletes anything (see
    /// `RemoteImageTrimGate`).
    private var trimGate: RemoteImageTrimGate?
    private var clearing = false
    private var clearingWaiters: [CheckedContinuation<Void, Never>] = []
    private nonisolated let clearGeneration = DiskClearGeneration()
    private let fm = FileManager.default

    /// Readable synchronously by callers scheduling detached writes.
    nonisolated var clearGenerationValue: Int { clearGeneration.value }

    init(root: URL? = nil,
         byteLimit: Int64 = 512 * 1024 * 1024,
         trimInterval: Int = 32) {
        self.root = root ?? Self.defaultRoot()
        self.byteLimit = byteLimit
        self.trimInterval = max(1, trimInterval)
    }

    nonisolated static func defaultRoot() -> URL {
        let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("BookqImageCache",
                                             isDirectory: true)
    }

    nonisolated static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Deterministic disk path for `url` in `scope`.
    nonisolated func fileURL(for url: URL, scope: String) -> URL {
        let scopeDir = root.appendingPathComponent(
            Self.sha256Hex(scope), isDirectory: true)
        return scopeDir.appendingPathComponent(
            Self.sha256Hex(url.absoluteString) + ".img",
            isDirectory: false)
    }

    /// Persist compressed bytes. Called from a detached task / actor
    /// executor so file I/O never blocks the main actor. `expectedClearGeneration`
    /// makes a write scheduled before `removeAll()` a no-op if that clear
    /// already happened (actor serialization closes the race).
    func write(_ data: Data, to fileURL: URL,
               expectedClearGeneration: Int? = nil) {
        guard !clearing else { return }
        if let expectedClearGeneration,
           expectedClearGeneration != clearGeneration.value {
            return
        }
        do {
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            return
        }
        writesSinceTrim += 1
        if writesSinceTrim >= trimInterval, !trimInProgress {
            writesSinceTrim = 0
            trimInProgress = true
            let root = self.root
            let limit = self.byteLimit
            let disk = self
            let generationBox = self.clearGeneration
            let generation = generationBox.value
            let gate = self.trimGate
            let task = Task.detached(priority: .utility) {
                Self.trim(
                    root: root, limit: limit,
                    clearGeneration: generationBox,
                    expectedClearGeneration: generation,
                    pause: gate)
                await disk.finishTrim()
            }
            trimTask = task
        }
    }

    private func finishTrim() {
        trimInProgress = false
        trimTask = nil
    }

    /// Mark a hit as recently used (LRU). Cheap metadata update.
    func touch(_ fileURL: URL) {
        guard fm.fileExists(atPath: fileURL.path) else { return }
        try? fm.setAttributes([.modificationDate: Date()],
                              ofItemAtPath: fileURL.path)
    }

    /// Invalidate writes/trims from before this clear, wait for any running
    /// trim to stop touching the directory, then remove the cache root.
    func removeAll() async {
        clearGeneration.increment()
        clearing = true
        let waiters = clearingWaiters
        clearingWaiters = []
        for waiter in waiters { waiter.resume() }
        let pending = trimTask
        pending?.cancel()
        await pending?.value
        writesSinceTrim = 0
        try? fm.removeItem(at: root)
        clearing = false
    }

    /// Test seams: pause a trim before it deletes anything, and observe a
    /// `removeAll()` that has started clearing.
    func setTrimGateForTesting(_ gate: RemoteImageTrimGate?) {
        trimGate = gate
    }

    /// Returns once a `removeAll()` has started clearing (it is waiting for
    /// the trim it cancelled). Returns at once when one already started.
    func waitUntilClearingForTesting() async {
        if clearing { return }
        await withCheckedContinuation { clearingWaiters.append($0) }
    }

    /// True while a `removeAll()` is clearing (waiting for its trim).
    var isClearingForTesting: Bool { clearing }

    func totalBytes() -> Int64 {
        Self.directorySize(root)
    }

    /// Test seam: run a trim synchronously.
    func trimNow() {
        writesSinceTrim = 0
        Self.trim(root: root, limit: byteLimit)
    }

    nonisolated static func directorySize(_ root: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: keys),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    /// Global LRU trim across all scopes under `root`. Keeps 80% of the
    /// cap after crossing it. Runs off the loading path.
    private nonisolated static func trim(root: URL, limit: Int64,
                                          clearGeneration: DiskClearGeneration? = nil,
                                          expectedClearGeneration: Int? = nil,
                                          pause: RemoteImageTrimGate? = nil) {
        guard limit > 0 else { return }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
        ]
        guard let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]) else { return }
        var files: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: keys),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            files.append((url, size, vals.contentModificationDate ?? .distantPast))
            total += size
        }
        guard total > limit else { return }
        // After the listing and before the first deletion: a test can hold
        // a clear here to make it overlap the trim.
        pause?.pause()
        let target = limit * 8 / 10
        files.sort { $0.date < $1.date }
        for file in files {
            guard total > target else { break }
            if Task.isCancelled { break }
            if let clearGeneration, let expectedClearGeneration,
               clearGeneration.value != expectedClearGeneration {
                break
            }
            if (try? fm.removeItem(at: file.url)) != nil {
                total -= file.size
            }
        }
    }
}

/// Test seam for the clear/trim race: the trim calls `pause()` after it has
/// listed the cache and before it deletes anything; it blocks there until
/// the test calls `release()`. `waitUntilEntered()` waits until it got
/// there, so the test does not rely on timing.
final class RemoteImageTrimGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasEntered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private let proceed = DispatchSemaphore(value: 0)

    /// Called by the trim, on its detached (synchronous) task.
    func pause() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            hasEntered = true
            let waiting = enteredWaiters
            enteredWaiters = []
            return waiting
        }
        for waiter in waiters { waiter.resume() }
        // A bounded wait: a test that fails before releasing the gate must
        // not leave this detached thread blocked forever.
        _ = proceed.wait(timeout: .now() + 10)
    }

    /// Waits until the trim has reached the pause.
    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if hasEntered { return true }
                enteredWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        proceed.signal()
    }
}
