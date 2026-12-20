import ImageIO
import UIKit
import XCTest
@testable import Bookq

/// RemoteImageLoader cache-epoch tests — a fetch that outlives a
/// server/account switch (clear()) must not write the old scope's
/// image back into the cache.
@MainActor
final class RemoteImageLoaderTests: XCTestCase {
    /// 1x1 transparent PNG.
    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    private func makePNG(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return image.pngData()!
    }

    /// Review fix — in-flight fetch completing after clear() returns nil
    /// and does not re-cache the stale image; the next load refetches.
    func testClearDropsInFlightFetch() async {
        let png = self.png
        let loader = RemoteImageLoader()
        loader.fetcher = { _ in
            try await Task.sleep(nanoseconds: 200_000_000)
            return png
        }
        let url = URL(string: "https://x.example/image/a/1.jpg")!
        async let pending = loader.load(url)
        try? await Task.sleep(nanoseconds: 50_000_000)
        loader.clear()
        let stale = await pending
        XCTAssertNil(stale)                      // stale fetch dropped
        XCTAssertNil(loader.image(for: url))     // and never re-cached
        loader.fetcher = { _ in png }
        let fresh = await loader.load(url)
        XCTAssertNotNil(fresh)                   // new epoch refetches
        XCTAssertNotNil(loader.image(for: url))
    }

    func testLoadCachesAcrossCalls() async {
        let png = self.png
        let loader = RemoteImageLoader()
        var calls = 0
        loader.fetcher = { _ in calls += 1; return png }
        let url = URL(string: "https://x.example/image/a/1.jpg")!
        let first = await loader.load(url)
        let second = await loader.load(url)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)                  // cache hit
        XCTAssertEqual(calls, 1)
    }

    /// Downsampled renditions are cached under their own key and never
    /// materialize more pixels than the requested cap.
    func testDownsampleRenditionIsCappedAndKeyedSeparately() async {
        let data = makePNG(width: 400, height: 200)
        let loader = RemoteImageLoader()
        loader.fetcher = { _ in data }
        let url = URL(string: "https://x.example/image/a/big.png")!
        let small = await loader.load(url, maxPixelSize: 100)
        XCTAssertNotNil(small)
        let smallLongest = max(small?.size.width ?? 0, small?.size.height ?? 0)
        XCTAssertLessThanOrEqual(smallLongest, 100.5)
        XCTAssertNotNil(loader.image(for: url, maxPixelSize: 100))
        XCTAssertNil(loader.image(for: url), "full rendition key is distinct")

        let full = await loader.load(url)
        XCTAssertNotNil(full)
        let fullLongest = max(full?.size.width ?? 0, full?.size.height ?? 0)
        XCTAssertEqual(fullLongest, 400, accuracy: 1.5)
    }

    /// Concurrent requests for the same URL/rendition share one fetch.
    func testConcurrentLoadsDedupe() async {
        let data = makePNG(width: 120, height: 160)
        let loader = RemoteImageLoader()
        var calls = 0
        loader.fetcher = { _ in
            calls += 1
            try? await Task.sleep(nanoseconds: 60_000_000)
            return data
        }
        let url = URL(string: "https://x.example/image/a/dup.png")!
        async let a = loader.load(url, maxPixelSize: 96)
        async let b = loader.load(url, maxPixelSize: 96)
        let (ia, ib) = await (a, b)
        XCTAssertNotNil(ia)
        XCTAssertNotNil(ib)
        XCTAssertEqual(calls, 1)
    }

    /// Prefetch warms the same cache key a visible cell requests, so the
    /// cell paints synchronously without a second fetch.
    func testPrefetchWarmsVisibleRendition() async {
        let data = makePNG(width: 200, height: 300)
        let loader = RemoteImageLoader()
        var calls = 0
        loader.fetcher = { _ in calls += 1; return data }
        let url = URL(string: "https://x.example/thumb/a/cover.png")!
        loader.prefetch([url], maxPixelSize: 128)
        await loader.flushPendingWorkForTesting()
        XCTAssertNotNil(loader.image(for: url, maxPixelSize: 128))
        let visible = await loader.load(url, maxPixelSize: 128)
        XCTAssertNotNil(visible)
        XCTAssertEqual(calls, 1)
    }

    // MARK: - Regression tests from cross-review feedback

    private func makeJPEG(width: Int, height: Int,
                          orientation: UInt32) -> Data {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(UIColor.red.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = ctx.makeImage()!
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(
            out, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(
            dest, cg,
            [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// Full-fidelity decode used to bypass EXIF orientation (raw
    /// CGImageSourceCreateImageAtIndex + `.up`), rotating pages 90° when
    /// a settled page replaced its fast rendition. Both renditions must
    /// agree with the EXIF-transform path.
    func testFullQualityDecodeHonorsExifOrientation() {
        let data = makeJPEG(width: 200, height: 100, orientation: 6)
        let full = RemoteImageLoader.decodeSync(data, maxPixelSize: nil)
        XCTAssertNotNil(full)
        XCTAssertEqual(full?.size.width ?? 0, 100, accuracy: 1.5)
        XCTAssertEqual(full?.size.height ?? 0, 200, accuracy: 1.5)
        XCTAssertEqual(full?.imageOrientation, .up)

        let fast = RemoteImageLoader.decodeSync(data, maxPixelSize: 1600)
        XCTAssertEqual(fast?.size.width ?? 0, 100, accuracy: 1.5)
        XCTAssertEqual(fast?.size.height ?? 0, 200, accuracy: 1.5)
    }

    /// Network bytes survive a new loader instance (app relaunch) and the
    /// second launch decodes locally without calling the fetcher.
    func testDiskCachePersistsBytesAcrossLoaderInstances() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RemoteImageDiskCache(root: root)
        let url = URL(string: "https://x.example/image/a/disk.png")!
        let data = makePNG(width: 240, height: 160)

        let first = RemoteImageLoader(diskCache: disk)
        first.diskScopeProvider = { "h|u" }
        first.trackPendingWritesForTesting = true
        first.fetcher = { _ in data }
        let img1 = await first.load(url, maxPixelSize: 128)
        XCTAssertNotNil(img1)
        await first.flushPendingWorkForTesting()
        let fileURL = disk.fileURL(for: url, scope: "h|u")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        var calls = 0
        let second = RemoteImageLoader(diskCache: disk)
        second.diskScopeProvider = { "h|u" }
        second.fetcher = { _ in
            calls += 1
            return data
        }
        let img2 = await second.load(url, maxPixelSize: 128)
        XCTAssertNotNil(img2)
        XCTAssertEqual(calls, 0, "second launch should read disk bytes")
        XCTAssertLessThanOrEqual(max(img2?.size.width ?? 0,
                                     img2?.size.height ?? 0), 128.5)
    }

    func testDiskCacheIsPartitionedByScope() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RemoteImageDiskCache(root: root)
        let url = URL(string: "https://x.example/image/a/scope.png")!
        let data = makePNG(width: 100, height: 100)

        let first = RemoteImageLoader(diskCache: disk)
        first.diskScopeProvider = { "host|alice" }
        first.trackPendingWritesForTesting = true
        first.fetcher = { _ in data }
        _ = await first.load(url)
        await first.flushPendingWorkForTesting()
        let fileURL = disk.fileURL(for: url, scope: "host|alice")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        var calls = 0
        let second = RemoteImageLoader(diskCache: disk)
        second.diskScopeProvider = { "host|bob" }
        second.fetcher = { _ in calls += 1; return data }
        let image = await second.load(url)
        XCTAssertNotNil(image)
        XCTAssertEqual(calls, 1, "another account scope must miss disk")
    }

    func testCorruptDiskFileFallsBackToNetwork() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RemoteImageDiskCache(root: root)
        let url = URL(string: "https://x.example/image/a/corrupt.png")!
        let fileURL = disk.fileURL(for: url, scope: "s")
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("not an image".utf8).write(to: fileURL)

        var calls = 0
        let loader = RemoteImageLoader(diskCache: disk)
        loader.diskScopeProvider = { "s" }
        loader.fetcher = { _ in
            calls += 1
            return self.makePNG(width: 80, height: 80)
        }
        let image = await loader.load(url)
        XCTAssertNotNil(image)
        XCTAssertEqual(calls, 1)
    }

    func testDiskCacheTrimsOldestFilesToLimit() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RemoteImageDiskCache(root: root, byteLimit: 100, trimInterval: 1000)
        let urls = (0..<3).map {
            URL(string: "https://x.example/image/a/trim-\($0).jpg")!
        }
        let payload = Data(repeating: 7, count: 40)
        for url in urls {
            await disk.write(payload, to: disk.fileURL(for: url, scope: "s"))
        }
        let fm = FileManager.default
        let files = urls.map { disk.fileURL(for: $0, scope: "s") }
        // Deterministic mtimes: files[0] oldest, files[2] newest.
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                              ofItemAtPath: files[0].path)
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)],
                              ofItemAtPath: files[1].path)
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)],
                              ofItemAtPath: files[2].path)
        await disk.trimNow()
        XCTAssertFalse(fm.fileExists(atPath: files[0].path))
        XCTAssertTrue(fm.fileExists(atPath: files[1].path))
        XCTAssertTrue(fm.fileExists(atPath: files[2].path))
        let total = await disk.totalBytes()
        XCTAssertLessThanOrEqual(total, 80)
    }

    // MARK: - Second-review feedback regressions

    /// A visible load joining an in-flight low-priority prefetch must not
    /// cancel and restart the fetch (which discarded transferred bytes).
    func testVisibleLoadJoinsInFlightPrefetchWithoutRefetching() async {
        let data = makePNG(width: 120, height: 160)
        let gate = RemoteImageFetchGate(payload: data)
        let loader = RemoteImageLoader()
        loader.fetcher = { url in await gate.fetch(url) }
        let url = URL(string: "https://x.example/image/a/join.png")!
        let joined = expectation(description: "visible load joined")
        loader.joinObserverForTesting = { joined.fulfill() }
        loader.prefetch([url], maxPixelSize: 96, priority: .utility)
        await gate.waitUntilFirstFetchStarts()
        let visible = Task { @MainActor in
            await loader.load(url, maxPixelSize: 96, priority: .userInitiated)
        }
        await fulfillment(of: [joined], timeout: 2)
        await gate.releaseAll()
        let image = await visible.value
        XCTAssertNotNil(image)
        await loader.flushPendingWorkForTesting()
        let calls = await gate.callCount()
        XCTAssertEqual(calls, 1, "visible load must share the in-flight fetch")
    }

    /// clearAllCaches removes memory and disk, and a detached write that was
    /// scheduled before the clear must not resurrect a file afterwards.
    func testClearAllCachesPurgesMemoryAndDisk() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RemoteImageDiskCache(root: root)
        let loader = RemoteImageLoader(diskCache: disk)
        loader.diskScopeProvider = { "s" }
        loader.trackPendingWritesForTesting = true
        let data = makePNG(width: 96, height: 96)
        loader.fetcher = { _ in data }
        let url = URL(string: "https://x.example/image/a/clear.png")!
        let image = await loader.load(url)
        XCTAssertNotNil(image)
        await loader.flushPendingWorkForTesting()
        let fileURL = disk.fileURL(for: url, scope: "s")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNotNil(loader.image(for: url))

        let staleGeneration = disk.clearGenerationValue
        await loader.clearAllCaches()
        XCTAssertNil(loader.image(for: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // A late write scheduled with the pre-clear generation is ignored.
        await disk.write(data, to: fileURL,
                         expectedClearGeneration: staleGeneration)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }
    /// Clearing while a fetch is in flight must reject both the late memory
    /// store and the disk write, even if the fetcher ignores cancellation.
    func testClearAllCachesDuringFetchDoesNotWriteDisk() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RemoteImageDiskCache(root: root)
        let loader = RemoteImageLoader(diskCache: disk)
        loader.diskScopeProvider = { "s" }
        loader.trackPendingWritesForTesting = true
        let data = makePNG(width: 80, height: 80)
        let gate = RemoteImageFetchGate(payload: data)
        loader.fetcher = { url in await gate.fetch(url) }
        let url = URL(string: "https://x.example/image/a/clear-race.png")!

        let loadTask = Task { @MainActor in await loader.load(url) }
        await gate.waitUntilFirstFetchStarts()
        await loader.clearAllCaches()
        await gate.releaseAll()
        let image = await loadTask.value
        await loader.flushPendingWorkForTesting()

        XCTAssertNil(image)
        let fileURL = disk.fileURL(for: url, scope: "s")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path),
                       "late fetch must not write after clear")
    }

    /// removeAll waits for a running trim (paused here after it listed the
    /// cache and before it deletes anything), and a write after clear
    /// survives it. Without the wait the clear finishes while the trim is
    /// still held, and the trim can delete a file rewritten at the same
    /// path after the clear.
    func testRemoveAllWaitsForPendingTrim() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = RemoteImageDiskCache(root: root, byteLimit: 16,
                                        trimInterval: 1)
        let gate = RemoteImageTrimGate()
        await disk.setTrimGateForTesting(gate)
        let url = URL(string: "https://x.example/image/a/trim-race.jpg")!
        let fileURL = disk.fileURL(for: url, scope: "s")
        await disk.write(Data(repeating: 1, count: 32), to: fileURL)
        await gate.waitUntilEntered()

        let finished = LockedFlag()
        let clear = Task {
            await disk.removeAll()
            finished.set()
        }
        await disk.waitUntilClearingForTesting()
        // Let a clear that does not wait for its trim finish and report.
        for _ in 0..<20 { await Task.yield() }
        let stillClearing = await disk.isClearingForTesting
        XCTAssertTrue(stillClearing, "removeAll finished while its trim was paused")
        XCTAssertFalse(finished.isSet, "removeAll finished while its trim was paused")

        gate.release()
        await clear.value
        XCTAssertTrue(finished.isSet)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        // A write after removeAll completes must survive the awaited trim.
        await disk.setTrimGateForTesting(nil)
        await disk.write(Data([1]), to: fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }
}

/// Thread-safe completion flag for a task that reports from another actor.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private actor RemoteImageFetchGate {
    private let payload: Data
    private var calls = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Data, Never>] = []

    init(payload: Data) { self.payload = payload }

    func fetch(_ url: URL) async -> Data {
        calls += 1
        let waiting = startWaiters
        startWaiters = []
        for waiter in waiting { waiter.resume() }
        return await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilFirstFetchStarts() async {
        if calls > 0 { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseAll() {
        let waiting = releaseWaiters
        releaseWaiters = []
        for waiter in waiting { waiter.resume(returning: payload) }
    }

    func callCount() -> Int { calls }
}
