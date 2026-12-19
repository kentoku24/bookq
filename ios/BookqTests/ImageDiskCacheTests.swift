import XCTest
@testable import Bookq

final class ImageDiskCacheTests: XCTestCase {
    private func tempRoot(_ name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("bookq-image-disk-tests-\(name)", isDirectory: true)
    }

    func testStoreThenReadReturnsDataETagAndValidationTime() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        let data = Data([1, 2, 3, 4])

        try await cache.store(data, etag: "etag-1", forKey: "key-a")
        let entry = await cache.entry(forKey: "key-a")

        XCTAssertEqual(entry?.data, data)
        XCTAssertEqual(entry?.etag, "etag-1")
        XCTAssertNotNil(entry?.fetchedAt)
        XCTAssertNotNil(entry?.accessedAt)
    }

    func testLRUTrimKeepsRecentlyAccessedEntry() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 25)
        let bytes = Data(repeating: 1, count: 10)
        try await cache.store(bytes, etag: nil, forKey: "a")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await cache.store(bytes, etag: nil, forKey: "b")
        let accessedA = await cache.entry(forKey: "a")
        XCTAssertNotNil(accessedA, "reading A makes B the older entry")

        try await cache.store(bytes, etag: nil, forKey: "c")

        // Trim runs off the store path; wait for its completion hook instead
        // of polling the directory/timeouts so the test is deterministic.
        await cache.waitForPendingTrim()
        let finalA = await cache.entry(forKey: "a")
        let finalB = await cache.entry(forKey: "b")
        let finalC = await cache.entry(forKey: "c")
        XCTAssertNotNil(finalA)
        XCTAssertNil(finalB, "least-recently-used B should be trimmed first")
        XCTAssertNotNil(finalC)
    }

    func testCorruptMetadataTreatsEntryAsAbsent() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        try await cache.store(Data([1, 2, 3]), etag: "e", forKey: "key")
        let files = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        let meta = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        try Data("not json".utf8).write(to: meta)

        let corruptEntry = await cache.entry(forKey: "key")
        XCTAssertNil(corruptEntry)
    }

    func testUsageBytesReflectsStoredFilesAndDeletion() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        let emptyUsage = await cache.usageBytes()
        XCTAssertEqual(emptyUsage, 0)

        try await cache.store(Data(repeating: 1, count: 32), etag: "e", forKey: "key")
        let populated = await cache.usageBytes()
        XCTAssertGreaterThanOrEqual(populated, 32)

        try await cache.removeAll()
        let clearedUsage = await cache.usageBytes()
        XCTAssertEqual(clearedUsage, 0)
    }

    func testRemoveExpectedDataDoesNotDeleteReplacedEntry() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        let corrupt = Data([1, 2, 3])
        let repaired = Data([4, 5, 6])
        try await cache.store(corrupt, etag: nil, forKey: "key")
        try await cache.store(repaired, etag: nil, forKey: "key")

        await cache.remove(forKey: "key", expectedData: corrupt)

        let entry = await cache.entry(forKey: "key")
        XCTAssertEqual(entry?.data, repaired)
    }

    func testRemoveExpectedDataDeletesMatchingEntry() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        let corrupt = Data([1, 2, 3])
        try await cache.store(corrupt, etag: nil, forKey: "key")

        await cache.remove(forKey: "key", expectedData: corrupt)

        let entry = await cache.entry(forKey: "key")
        XCTAssertNil(entry)
    }

    func testRemoveAllDeletesOnlyScopedRoot() async throws {
        let parent = tempRoot()
        let root = parent.appendingPathComponent("scope", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let outside = parent.appendingPathComponent("outside.txt")
        try Data([9]).write(to: outside)
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        try await cache.store(Data([1]), etag: nil, forKey: "key")

        try await cache.removeAll()

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    /// User-facing clear must empty the SAME scoped directory and still
    /// allow that directory to accept new writes. Unlike measurement's old
    /// namespace hop, a later pipeline restart must never resurrect bytes by
    /// reselecting a previously retired generation.
    func testClearEmptiesSameRootAndAllowsRewrite() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        let first = Data([1, 2, 3])
        let second = Data([4, 5, 6])
        try await cache.store(first, etag: "e1", forKey: "key")

        try await cache.clear()
        let clearedEntry = await cache.entry(forKey: "key")
        let clearedUsage = await cache.usageBytes()
        XCTAssertNil(clearedEntry)
        XCTAssertEqual(clearedUsage, 0)

        try await cache.store(second, etag: "e2", forKey: "key")
        let rewritten = await cache.entry(forKey: "key")
        XCTAssertEqual(rewritten?.data, second)
        XCTAssertEqual(rewritten?.etag, "e2")
    }

    /// Writes that belonged to the pre-clear generation are ordered by the
    /// actor and then rejected by generation, so they cannot repopulate the
    /// cache after the user cleared it.
    func testStaleGenerationWriteDoesNotRepopulateAfterClear() async throws {
        let root = tempRoot()
        let cache = ImageDiskCache(root: root, capacityBytes: 1024)
        let generation = await cache.mutationGeneration

        try await cache.clear()
        try await cache.store(
            Data([1, 2, 3]), etag: nil, forKey: "key",
            expectedGeneration: generation)

        let entry = await cache.entry(forKey: "key")
        let usage = await cache.usageBytes()
        XCTAssertNil(entry)
        XCTAssertEqual(usage, 0)
    }

    /// The first estimate after cache creation is scanned off the actor and
    /// reconciles a same-size overwrite that happened during the scan. A
    /// double-counted estimate would exceed capacity and evict an entry.
    func testInitialEstimateReconcilesOverwriteDuringBlockedScan() async throws {
        let root = tempRoot()
        let seed = ImageDiskCache(root: root, capacityBytes: 1_000_000)
        let bytes = Data(repeating: 1, count: 10)
        try await seed.store(bytes, etag: nil, forKey: "a")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await seed.store(bytes, etag: nil, forKey: "b")
        await seed.waitForInitialEstimate()

        let scanGate = DiskTestGate()
        let cache = ImageDiskCache(
            root: root, capacityBytes: 25,
            initialScanHookForTesting: { await scanGate.enterAndWait() })
        await scanGate.waitUntilEntered()
        // Overwrite an existing payload with the same byte count while the
        // initial scan is paused. The correct total stays 20 (capacity 25).
        let replacement = Data(repeating: 2, count: 10)
        try await cache.store(replacement, etag: nil, forKey: "a")
        await scanGate.release()
        await cache.waitForInitialEstimate()
        await cache.waitForPendingTrim()

        let a = await cache.entry(forKey: "a")
        let b = await cache.entry(forKey: "b")
        XCTAssertEqual(a?.data, replacement)
        XCTAssertNotNil(b, "same-size overwrite must not be double counted into a trim")
    }

    /// A clear while a trim snapshot is paused cancels that trim before it
    /// deletes anything; a file rewritten to an old snapshot path survives.
    func testClearDuringTrimCancelsStaleSnapshotDeletion() async throws {
        let root = tempRoot()
        let snapshotGate = DiskTestGate()
        let cache = ImageDiskCache(
            root: root, capacityBytes: 25,
            trimSnapshotHookForTesting: { await snapshotGate.enterAndWait() })
        await cache.waitForInitialEstimate()
        let bytes = Data(repeating: 1, count: 10)
        try await cache.store(bytes, etag: nil, forKey: "a")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await cache.store(bytes, etag: nil, forKey: "b")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await cache.store(bytes, etag: nil, forKey: "c")
        await snapshotGate.waitUntilEntered()

        try await cache.clear()
        let replacement = Data(repeating: 2, count: 5)
        try await cache.store(replacement, etag: nil, forKey: "a")
        await snapshotGate.release()
        await cache.waitForPendingTrim()

        let entry = await cache.entry(forKey: "a")
        XCTAssertEqual(entry?.data, replacement,
                       "canceled trim must not delete a post-clear rewrite")
    }

    /// Recovering an interrupted clear also cancels an active trim and resets
    /// the estimate so a rewritten file is neither counted stale nor deleted.
    func testInterruptedClearRecoveryCancelsActiveTrim() async throws {
        let root = tempRoot()
        let snapshotGate = DiskTestGate()
        let cache = ImageDiskCache(
            root: root, capacityBytes: 25,
            trimSnapshotHookForTesting: { await snapshotGate.enterAndWait() })
        await cache.waitForInitialEstimate()
        let bytes = Data(repeating: 1, count: 10)
        try await cache.store(bytes, etag: nil, forKey: "a")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await cache.store(bytes, etag: nil, forKey: "b")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await cache.store(bytes, etag: nil, forKey: "c")
        await snapshotGate.waitUntilEntered()

        let marker = root.deletingLastPathComponent()
            .appendingPathComponent(".\(root.lastPathComponent).clearing")
        try Data().write(to: marker)
        let replacement = Data(repeating: 3, count: 5)
        try await cache.store(replacement, etag: nil, forKey: "a")
        await snapshotGate.release()
        await cache.waitForPendingTrim()

        let entry = await cache.entry(forKey: "a")
        XCTAssertEqual(entry?.data, replacement,
                       "recovered clear must cancel the old snapshot trim")
    }

    func testGlobalTrimEvictsOldestAcrossScopes() async throws {
        let base = tempRoot()
        let rootA = base.appendingPathComponent("scopeA", isDirectory: true)
        let rootB = base.appendingPathComponent("scopeB", isDirectory: true)
        let cacheA = ImageDiskCache(root: rootA, capacityBytes: 1024)
        let cacheB = ImageDiskCache(root: rootB, capacityBytes: 1024)
        let bytes = Data(repeating: 1, count: 10)
        try await cacheA.store(bytes, etag: nil, forKey: "a")
        try await Task.sleep(nanoseconds: 20_000_000)
        try await cacheB.store(bytes, etag: nil, forKey: "b")

        ImageDiskCache.trimGlobal(root: base, limitBytes: 15)

        let entryA = await cacheA.entry(forKey: "a")
        let entryB = await cacheB.entry(forKey: "b")
        XCTAssertNil(entryA, "oldest scope payload should be evicted first")
        XCTAssertNotNil(entryB)
    }

    /// A process can die after the clear marker is written but before the
    /// recursive directory removal finishes. On the next cache instance the
    /// sibling marker must suppress those stale bytes, complete the removal,
    /// and then allow the same scoped directory to be reused.
    func testInterruptedClearMarkerSuppressesStaleBytesAndRecovers() async throws {
        let root = tempRoot()
        let first = ImageDiskCache(root: root, capacityBytes: 1024)
        try await first.store(Data([1, 2, 3]), etag: nil, forKey: "key")
        let marker = root.deletingLastPathComponent()
            .appendingPathComponent(".\(root.lastPathComponent).clearing")
        try Data().write(to: marker)

        let restarted = ImageDiskCache(root: root, capacityBytes: 1024)
        let staleEntry = await restarted.entry(forKey: "key")
        XCTAssertNil(staleEntry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        try await restarted.store(Data([4, 5, 6]), etag: nil, forKey: "key")
        let rewritten = await restarted.entry(forKey: "key")
        XCTAssertEqual(rewritten?.data, Data([4, 5, 6]))
    }

}

private actor DiskTestGate {
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var released = false

    func enterAndWait() async {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}
