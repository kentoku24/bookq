import os
import UIKit
import XCTest
@testable import Bookq

/// ImagePipeline: dedup, caches, epoch, decode sizing, offline-first.
/// Each test gets its own pipeline over a temp disk root; fetches are
/// injected closures that count their calls.
@MainActor
final class ImagePipelineTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImagePipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    /// Thread-safe call counter — Swift 6 forbids mutating a captured var
    /// from the @Sendable fetch closures.
    private final class Counter: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: 0)
        func increment() { state.withLock { $0 += 1 } }
        var value: Int { state.withLock { $0 } }
    }

    private var diskRoot: URL { root.appendingPathComponent("disk", isDirectory: true) }

    /// Sleep for a stub fetch that only cancellation may end. Far longer
    /// than any test waits, so a loaded host cannot let it finish on its
    /// own and turn "was cancelled" into "completed".
    nonisolated private static let untilCancelled: UInt64 = 60_000_000_000

    private func makePipeline() -> ImagePipeline {
        ImagePipeline(diskRoot: diskRoot, memoryLimitBytes: 64 * 1024 * 1024,
                      aspectRatioFile: nil)
    }

    private static func config(
        scope: String = "h|a@x",
        fetch: @escaping @Sendable (URL) async throws -> Data,
        offlineFile: @escaping @Sendable (URL) async -> URL? = { _ in nil }
    ) -> ImagePipeline.Configuration {
        ImagePipeline.Configuration(scope: scope, fetch: fetch, offlineFile: offlineFile)
    }

    /// Opaque PNG of exactly `width`×`height` pixels.
    private static func makePNG(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static func pageURL(_ path: String) throws -> URL {
        try XCTUnwrap(URL(string: "https://x.example/view/" + path))
    }

    private static func pixelSize(_ image: DecodedImage) -> CGSize {
        CGSize(width: image.image.size.width * image.image.scale,
               height: image.image.size.height * image.image.scale)
    }

    /// Polls `condition` every 10 ms until it holds or `timeout` passes.
    /// The limit is only a ceiling for a condition that never comes true
    /// — a condition that holds returns at the next poll, so a generous
    /// value costs nothing on a quiet host. 3 s timed out at 3.2–3.5 s
    /// on a host running several builds at once (loadavg > 100).
    private func waitUntil(timeout: TimeInterval = 30,
                           _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - Tests

    func testUnconfiguredPipelineThrowsNotConfigured() async throws {
        let pipeline = makePipeline()
        let request = ImageRequest(url: try Self.pageURL("a/1.png"), target: .original)
        do {
            _ = try await pipeline.image(request)
            XCTFail("expected notConfigured")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .notConfigured)
        }
    }

    /// Concurrent callers share one decode per request and one byte fetch
    /// per URL — even across different targets.
    func testConcurrentRequestsShareOneFetch() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in
            calls.increment()
            try await Task.sleep(nanoseconds: 150_000_000)
            return png
        }))
        let url = try Self.pageURL("a/1.png")
        let fit = ImageRequest(url: url, target: .fit(width: 20, height: 20))
        let full = ImageRequest(url: url, target: .original)
        async let first = pipeline.image(fit)
        async let second = pipeline.image(fit)
        async let third = pipeline.image(full)
        let (a, b, c) = try await (first, second, third)
        XCTAssertEqual(calls.value, 1)
        XCTAssertTrue(a.image === b.image, "same request → one decode")
        XCTAssertEqual(Self.pixelSize(c), CGSize(width: 40, height: 60))
        XCTAssertLessThanOrEqual(max(Self.pixelSize(a).width, Self.pixelSize(a).height), 20)
    }

    /// A memory hit never refetches (RemoteImageLoaderTests parity).
    func testCacheHitDoesNotRefetch() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in calls.increment(); return png }))
        let request = ImageRequest(url: try Self.pageURL("a/1.png"),
                                   target: .fit(width: 30, height: 30))
        let first = try await pipeline.image(request)
        let second = try await pipeline.image(request)
        XCTAssertEqual(calls.value, 1)
        XCTAssertTrue(first.image === second.image)
        XCTAssertNotNil(pipeline.cached(request))
        // A smaller box is served by the decode already in memory.
        let smaller = ImageRequest(url: request.url, target: .fit(width: 10, height: 10))
        XCTAssertNotNil(pipeline.cached(smaller))
    }

    /// Replaces RemoteImageLoaderTests.testClearDropsInFlightFetch: a
    /// fetch in flight across configure() returns `.cancelled`, is never
    /// cached (memory or disk), and the next request refetches.
    func testConfigureDropsInFlightFetch() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in
            calls.increment()
            try await Task.sleep(nanoseconds: Self.untilCancelled)
            return png
        }))
        let request = ImageRequest(url: try Self.pageURL("a/1.png"), target: .original)
        let pending = Task { () -> Result<DecodedImage, any Error> in
            do { return .success(try await pipeline.image(request)) } catch { return .failure(error) }
        }
        let started = await waitUntil { calls.value == 1 }
        XCTAssertTrue(started, "slow fetch never started")
        pipeline.configure(Self.config(fetch: { _ in calls.increment(); return png }))
        switch await pending.value {
        case .success:
            XCTFail("stale fetch must not deliver")
        case .failure(let error):
            XCTAssertEqual(error as? ImagePipelineError, .cancelled)
        }
        XCTAssertNil(pipeline.cached(request))
        let staleBytes = await pipeline.diskUsageBytes()
        XCTAssertEqual(staleBytes, 0)
        let fresh = try await pipeline.image(request)
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(Self.pixelSize(fresh), CGSize(width: 40, height: 60))
        XCTAssertNotNil(pipeline.cached(request))
    }

    /// reset() (logout) drops memory and leaves the pipeline unconfigured.
    func testResetClearsMemoryAndUnconfigures() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in png }))
        let request = ImageRequest(url: try Self.pageURL("a/1.png"), target: .original)
        _ = try await pipeline.image(request)
        XCTAssertNotNil(pipeline.cached(request))
        pipeline.reset()
        XCTAssertNil(pipeline.cached(request))
        do {
            _ = try await pipeline.image(request)
            XCTFail("expected notConfigured after reset")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .notConfigured)
        }
    }

    /// Bytes written by one pipeline are served by a new instance over the
    /// same root without a fetch; another scope does not see them.
    func testDiskCacheRoundTrip() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let request = ImageRequest(url: try Self.pageURL("a/1.png"), target: .original)
        let writer = makePipeline()
        writer.configure(Self.config(fetch: { _ in png }))
        _ = try await writer.image(request)
        // Wait for the final file, not just any bytes: the atomic write's
        // temp file already counts toward diskUsageBytes before its rename,
        // and a reader that looks in that window misses (seen under load).
        let disk = ImageDiskCache(root: diskRoot, scope: "h|a@x")
        let pageURL = request.url
        let landed = await waitUntil { disk.read(pageURL) != nil }
        XCTAssertTrue(landed, "fetched bytes never reached the disk cache")

        let offlineCalls = Counter()
        let reader = makePipeline()
        reader.configure(Self.config(fetch: { _ in
            offlineCalls.increment()
            throw URLError(.notConnectedToInternet)
        }))
        let served = try await reader.image(request)
        XCTAssertEqual(offlineCalls.value, 0)
        XCTAssertEqual(served.sourcePixelSize, CGSize(width: 40, height: 60))

        let otherCalls = Counter()
        let otherScope = makePipeline()
        otherScope.configure(Self.config(scope: "h|b@x", fetch: { _ in
            otherCalls.increment()
            return png
        }))
        _ = try await otherScope.image(request)
        XCTAssertEqual(otherCalls.value, 1, "another account must not read this scope's bytes")
    }

    /// clearDiskCache() empties the byte cache.
    func testClearDiskCache() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in png }))
        _ = try await pipeline.image(ImageRequest(url: try Self.pageURL("a/1.png"),
                                                  target: .original))
        let landed = await waitUntil { await pipeline.diskUsageBytes() > 0 }
        XCTAssertTrue(landed)
        await pipeline.clearDiskCache()
        let after = await pipeline.diskUsageBytes()
        XCTAssertEqual(after, 0)
    }

    /// A write issued before a clear (its generation taken before the
    /// clear) is dropped instead of landing in the emptied cache, and the
    /// cleared bytes stop being readable the moment the clear returns.
    func testWriteIssuedBeforeClearIsDropped() throws {
        let gate = ImageDiskGeneration()
        let disk = ImageDiskCache(root: diskRoot, scope: "h|a@x")
        let url = try Self.pageURL("a/1.png")
        let png = Self.makePNG(width: 4, height: 6)
        XCTAssertTrue(disk.write(png, for: url, generation: gate.current, gate: gate))
        XCTAssertNotNil(disk.read(url))
        let issuedBefore = gate.current
        ImageDiskCache.clear(root: diskRoot, gate: gate)
        XCTAssertNil(disk.read(url), "cleared bytes are still readable")
        XCTAssertFalse(disk.write(png, for: url, generation: issuedBefore, gate: gate),
                       "a write from before the clear came back")
        XCTAssertNil(disk.read(url))
        XCTAssertTrue(disk.write(png, for: url, generation: gate.current, gate: gate))
        XCTAssertNotNil(disk.read(url))
    }

    /// A clear the app was killed in leaves the moved-aside root behind.
    /// It no longer counts as cache, and the next launch (the first
    /// configure) deletes it.
    func testInterruptedClearIsFinishedOnNextLaunch() async throws {
        let png = Self.makePNG(width: 4, height: 6)
        let trash = root.appendingPathComponent(
            "disk" + ImageDiskCache.trashInfix + "interrupted", isDirectory: true)
        let scoped = trash.appendingPathComponent("0123456789abcdef", isDirectory: true)
        try FileManager.default.createDirectory(at: scoped, withIntermediateDirectories: true)
        try png.write(to: scoped.appendingPathComponent("page"))
        let pipeline = makePipeline()
        let usage = await pipeline.diskUsageBytes()
        XCTAssertEqual(usage, 0)
        pipeline.configure(Self.config(fetch: { _ in png }))
        let purged = await waitUntil { !FileManager.default.fileExists(atPath: trash.path) }
        XCTAssertTrue(purged, "the interrupted clear was not finished")
    }

    /// .fit decodes at the box, not the source: 400×600 into 100×100 →
    /// long side ≤ 100 px, aspect kept, scale 1.
    func testFitDecodeIsDownsampled() async throws {
        let png = Self.makePNG(width: 400, height: 600)
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in png }))
        let image = try await pipeline.image(ImageRequest(
            url: try Self.pageURL("a/big.png"), target: .fit(width: 100, height: 100)))
        let px = Self.pixelSize(image)
        XCTAssertLessThanOrEqual(max(px.width, px.height), 100)
        XCTAssertGreaterThanOrEqual(max(px.width, px.height), 99)
        XCTAssertEqual(px.width / px.height, 400.0 / 600.0, accuracy: 0.02)
        XCTAssertEqual(image.sourcePixelSize, CGSize(width: 400, height: 600))
        XCTAssertEqual(image.image.scale, 1)
        XCTAssertEqual(image.aspectRatio, 400.0 / 600.0, accuracy: 0.001)
    }

    /// A downloaded page wins over the network, and is not copied into
    /// the byte cache (it already lives on disk).
    func testOfflineFilePreferredOverNetwork() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let file = root.appendingPathComponent("offline-page.png")
        try png.write(to: file)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(
            fetch: { _ in calls.increment(); throw URLError(.notConnectedToInternet) },
            offlineFile: { _ in file }))
        let image = try await pipeline.image(ImageRequest(
            url: try Self.pageURL("a/1.png"), target: .original))
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(image.sourcePixelSize, CGSize(width: 40, height: 60))
        let bytes = await pipeline.diskUsageBytes()
        XCTAssertEqual(bytes, 0)
    }

    /// `OfflineFileIndex` names a candidate file for every page URL, also
    /// for pages never downloaded: a candidate that does not exist must
    /// fall through to the network, once.
    func testMissingOfflineCandidateFallsThroughToNetwork() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let missing = root.appendingPathComponent("not-downloaded.png")
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(
            fetch: { _ in calls.increment(); return png },
            offlineFile: { _ in missing }))
        let image = try await pipeline.image(ImageRequest(
            url: try Self.pageURL("a/1.png"), target: .original))
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(image.sourcePixelSize, CGSize(width: 40, height: 60))
    }

    /// The header's pixel size lands in the aspect-ratio store, shared by
    /// the /view and /image forms of the same page.
    func testAspectRatioRecorded() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in png }))
        let view = try Self.pageURL("a/2.png")
        let original = try XCTUnwrap(URL(string: "https://x.example/image/a/2.png"))
        XCTAssertNil(pipeline.aspectRatio(for: view))
        _ = try await pipeline.image(ImageRequest(url: view, target: .fit(width: 20, height: 20)))
        XCTAssertEqual(try XCTUnwrap(pipeline.aspectRatio(for: view)), 40.0 / 60.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(pipeline.aspectRatio(for: original)), 40.0 / 60.0,
                       accuracy: 0.001)
    }

    /// The aspect-ratio file round-trips through a new store instance.
    func testAspectRatioStorePersists() throws {
        let file = root.appendingPathComponent("ratios.json")
        let url = try Self.pageURL("a/3.png")
        let writer = AspectRatioStore(fileURL: file)
        writer.loadNow()
        writer.record(0.5, for: url)
        writer.saveNow()
        let reader = AspectRatioStore(fileURL: file)
        reader.loadNow()
        XCTAssertEqual(reader.ratio(for: url), 0.5)
    }

    /// HTTP failures map to `.unavailable(status:)` and are never cached:
    /// the next request fetches again.
    func testFailureMapsStatusAndIsNotCached() async throws {
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in
            calls.increment()
            throw APIError.status(404)
        }))
        let request = ImageRequest(url: try Self.pageURL("a/missing.png"), target: .original)
        for attempt in 1...2 {
            do {
                _ = try await pipeline.image(request)
                XCTFail("expected failure")
            } catch {
                XCTAssertEqual(error as? ImagePipelineError, .unavailable(status: 404))
            }
            XCTAssertEqual(calls.value, attempt)
        }
        XCTAssertNil(pipeline.cached(request))
    }

    /// Bytes that are not an image fail to decode and are never stored.
    func testUndecodableBytesFailAndAreNotStored() async throws {
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in Data("<html>proxy error</html>".utf8) }))
        do {
            _ = try await pipeline.image(ImageRequest(
                url: try Self.pageURL("a/bad.png"), target: .original))
            XCTFail("expected decodeFailed")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .decodeFailed)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let bytes = await pipeline.diskUsageBytes()
        XCTAssertEqual(bytes, 0)
    }

    /// When the only caller is cancelled (and no prefetch holds the job),
    /// the caller gets `.cancelled` at once and the fetch itself is
    /// cancelled after the orphan grace period.
    func testCancelledCallerCancelsOrphanedFetch() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let calls = Counter()
        let fetchCancelled = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in
            calls.increment()
            do {
                try await Task.sleep(nanoseconds: Self.untilCancelled)
            } catch {
                fetchCancelled.increment()
                throw error
            }
            return png
        }))
        let request = ImageRequest(url: try Self.pageURL("a/1.png"), target: .original)
        let caller = Task { try await pipeline.image(request) }
        let started = await waitUntil { calls.value == 1 }
        XCTAssertTrue(started)
        caller.cancel()
        do {
            _ = try await caller.value
            XCTFail("cancelled caller must not get an image")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .cancelled)
        }
        let aborted = await waitUntil { fetchCancelled.value == 1 }
        XCTAssertTrue(aborted, "orphaned fetch kept running")
    }

    /// prefetch() warms memory; a later prefetch without the request
    /// cancels it when nobody awaits it.
    func testPrefetchWarmsAndReleaseCancels() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in png }))
        let warm = ImageRequest(url: try Self.pageURL("a/1.png"),
                                target: .fit(width: 20, height: 20))
        await pipeline.prefetch([warm])
        let warmed = await waitUntil { pipeline.cached(warm) != nil }
        XCTAssertTrue(warmed)

        let calls = Counter()
        let fetchCancelled = Counter()
        let slow = makePipeline()
        slow.configure(Self.config(fetch: { _ in
            calls.increment()
            do {
                try await Task.sleep(nanoseconds: Self.untilCancelled)
            } catch {
                fetchCancelled.increment()
                throw error
            }
            return png
        }))
        let request = ImageRequest(url: try Self.pageURL("a/2.png"), target: .original)
        await slow.prefetch([request])
        let started = await waitUntil { calls.value == 1 }
        XCTAssertTrue(started)
        await slow.prefetch([])
        let cancelled = await waitUntil { fetchCancelled.value == 1 }
        XCTAssertTrue(cancelled, "released prefetch kept fetching")
        XCTAssertNil(slow.cached(request))
    }

    #if DEBUG
    /// `-uitestReset` also removes the image byte cache and the
    /// aspect-ratio file.
    func testUITestResetWipesImageCaches() throws {
        let disk = root.appendingPathComponent("BookqImages", isDirectory: true)
        let scoped = disk.appendingPathComponent("0123456789abcdef", isDirectory: true)
        try FileManager.default.createDirectory(at: scoped, withIntermediateDirectories: true)
        try Data([1]).write(to: scoped.appendingPathComponent("page"))
        let ratios = root.appendingPathComponent("bookq-aspect-ratios.json")
        try Data("{}".utf8).write(to: ratios)
        AppModel.wipeUITestImageCaches(diskRoot: disk, aspectRatioFile: ratios)
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ratios.path))
    }
    #endif
}
