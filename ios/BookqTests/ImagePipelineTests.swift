import BookqCore
import ImageIO
import os
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Bookq

/// ImagePipeline: dedup, caches, epoch, decode sizing, offline-first.
/// Each test gets its own pipeline over a temp disk root; fetches are
/// injected closures that count their calls. Background disk writes and
/// revalidations are awaited with `drainBackgroundWorkForTesting`, never
/// by sleeping; `waitUntil` is left for events no drain covers (a stub
/// fetch starting, a cancellation arriving).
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

    private func makePipeline(
        revalidationBackoff: RevalidationBackoff = RevalidationBackoff()
    ) -> ImagePipeline {
        ImagePipeline(diskRoot: diskRoot, memoryLimitBytes: 64 * 1024 * 1024,
                      aspectRatioFile: nil, revalidationBackoff: revalidationBackoff)
    }

    /// A server that sends no ETag: bytes are cached but never re-checked.
    private static func config(
        scope: String = "h|a@x",
        fetch: @escaping @Sendable (URL) async throws -> Data,
        offlineFile: @escaping @Sendable (URL) async -> URL? = { _ in nil }
    ) -> ImagePipeline.Configuration {
        ImagePipeline.Configuration(
            scope: scope,
            fetch: { url, _ in .data(try await fetch(url), etag: nil) },
            offlineFile: offlineFile)
    }

    /// The full fetch: the second argument is the If-None-Match ETag
    /// (nil on a plain fetch).
    private static func conditionalConfig(
        scope: String = "h|a@x",
        fetch: @escaping @Sendable (URL, String?) async throws -> ImageFetchResult
    ) -> ImagePipeline.Configuration {
        ImagePipeline.Configuration(scope: scope, fetch: fetch)
    }

    private static let day: TimeInterval = 24 * 60 * 60

    /// Puts `data` in the pipeline's disk cache as bytes fetched (or last
    /// confirmed) `age` seconds ago with `etag` — what an earlier launch
    /// would have left.
    private func seedDisk(_ data: Data, etag: String?, age: TimeInterval,
                          url: URL, scope: String = "h|a@x") {
        let gate = ImageDiskGeneration()
        let stored = ImageDiskCache(root: diskRoot, scope: scope).write(
            data, etag: etag, validatedAt: Date().addingTimeInterval(-age), for: url,
            generation: gate.current, gate: gate)
        XCTAssertTrue(stored, "could not seed the disk cache")
    }

    /// The default scope's disk cache — a Sendable value the polling
    /// closures can read from.
    private var disk: ImageDiskCache { ImageDiskCache(root: diskRoot, scope: "h|a@x") }

    /// A one-shot gate a stub fetch can park on until the test opens it.
    private final class Latch: Sendable {
        private struct State {
            var open = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        var isOpen: Bool { state.withLock { $0.open } }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { s -> Bool in
                    if s.open { return true }
                    s.waiters.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        func open() {
            let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.open = true
                defer { s.waiters = [] }
                return s.waiters
            }
            for waiter in waiters { waiter.resume() }
        }
    }

    /// Thread-safe last-value box for what a stub fetch saw.
    private final class Box<Value: Sendable>: Sendable {
        private let state: OSAllocatedUnfairLock<Value>
        init(_ value: Value) { state = OSAllocatedUnfairLock(initialState: value) }
        var value: Value {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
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

    /// A page shown at one size and wanted at another at once: its bytes are
    /// still on their way to the disk, and are not fetched again for that.
    func testBytesBeingWrittenAreNotFetchedAgain() async throws {
        // Quick to decode, slow to write.
        let png = Self.makePNG(width: 40, height: 60) + Data(count: 24 * 1024 * 1024)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in calls.increment(); return png }))
        for page in 1...5 {
            let url = try Self.pageURL("a/\(page).png")
            _ = try await pipeline.image(ImageRequest(url: url, target: .fit(width: 20, height: 20)))
            _ = try await pipeline.image(ImageRequest(url: url, target: .original))
            XCTAssertEqual(calls.value, page)
        }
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
        await writer.drainBackgroundWorkForTesting()
        XCTAssertNotNil(disk.read(request.url), "fetched bytes never reached the disk cache")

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
        await pipeline.drainBackgroundWorkForTesting()
        let before = await pipeline.diskUsageBytes()
        XCTAssertGreaterThan(before, 0)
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
        XCTAssertTrue(disk.write(png, etag: nil, validatedAt: Date(), for: url,
                                 generation: gate.current, gate: gate))
        XCTAssertNotNil(disk.read(url))
        let issuedBefore = gate.current
        ImageDiskCache.clear(root: diskRoot, gate: gate)
        XCTAssertNil(disk.read(url), "cleared bytes are still readable")
        XCTAssertFalse(disk.write(png, etag: nil, validatedAt: Date(), for: url,
                                  generation: issuedBefore, gate: gate),
                       "a write from before the clear came back")
        XCTAssertNil(disk.read(url))
        XCTAssertTrue(disk.write(png, etag: nil, validatedAt: Date(), for: url,
                                 generation: gate.current, gate: gate))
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

    /// JPEG of `width`×`height` stored pixels carrying EXIF `orientation`.
    private static func makeJPEG(width: Int, height: Int, orientation: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(UIColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let out = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image,
                                   [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }

    /// EXIF Orientation 6 (rotate 90° clockwise): 200×100 stored pixels
    /// display as 100×200. The display decode and the original both bake
    /// the rotation in (scale 1, `.up`), and the page's recorded shape is
    /// the rotated one — the reader lays the page out portrait.
    func testExifOrientationIsBakedIntoEveryDecode() async throws {
        let jpeg = try Self.makeJPEG(width: 200, height: 100, orientation: 6)
        let rotated = CGSize(width: 100, height: 200)
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in jpeg }))
        let url = try Self.pageURL("a/rotated.jpg")
        let display = try await pipeline.image(ImageRequest(
            url: url, target: .fit(width: 64, height: 64)))
        XCTAssertEqual(display.sourcePixelSize, rotated)
        XCTAssertEqual(Self.pixelSize(display), CGSize(width: 32, height: 64))
        XCTAssertEqual(display.image.imageOrientation, .up)
        let original = try await pipeline.image(ImageRequest(url: url, target: .original))
        XCTAssertEqual(original.sourcePixelSize, rotated)
        XCTAssertEqual(Self.pixelSize(original), rotated)
        XCTAssertEqual(original.image.imageOrientation, .up)
        XCTAssertEqual(try XCTUnwrap(pipeline.aspectRatio(for: url)), 0.5, accuracy: 0.001)
    }

    /// A zoomed page decodes at most `maxDecodePixels`, and that capped
    /// bitmap still serves a smaller box of the same page (covers agrees).
    func testZoomedDecodeIsCappedAtMaxDecodePixels() async throws {
        let png = Self.makePNG(width: 4000, height: 4000)   // 16 MP
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in png }))
        let url = try Self.pageURL("a/huge.png")
        let page = ImageRequest(url: url, target: .fit(width: 1408, height: 1408))
        let zoomed = PageImageView.zoomedRequest(page, factor: DecodeMath.maxZoomResolutionFactor)
        let image = try await pipeline.image(zoomed)
        let px = Self.pixelSize(image)
        // ImageIO sizes by the long side; the short one may round up.
        XCTAssertLessThanOrEqual(px.width * px.height, DecodeMath.maxDecodePixels * 1.002)
        XCTAssertNotNil(pipeline.cached(ImageRequest(url: url, target: .fit(width: 3840,
                                                                            height: 3840))),
                        "the capped decode covers a box it was capped from")
    }

    /// Every kind of view caps its decode at its own box: a browse cover
    /// stays cover-sized, a reader page slot-sized, a zoomed page at most
    /// 3× that box (`PageImageView.zoomedRequest`), and only `.original`
    /// decodes every source pixel. One 2400×3200 source, larger than every
    /// box, through all four.
    func testDecodeSizeIsCappedPerPurpose() async throws {
        let png = Self.makePNG(width: 2400, height: 3200)
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in png }))
        let thumbURL = try XCTUnwrap(URL(string: "https://x.example/thumb/a/big.png?w=400"))
        let pageURL = try Self.pageURL("a/big.png")

        // A 120×170 pt browse cover at 2× (aspect fill, shape unknown).
        let cover = try XCTUnwrap(RemoteImageView.imageRequest(
            for: thumbURL, layoutSize: CGSize(width: 120, height: 170), displayScale: 2,
            contentMode: .fill, resolutionScale: 1, aspectRatio: nil))
        // A page slot the session sized at 384×512 px (`decodeQuantum`
        // steps), and the same page zoomed to the 3× ceiling.
        let page = ImageRequest(url: pageURL, target: .fit(width: 384, height: 512))
        let zoomed = PageImageView.zoomedRequest(page, factor: DecodeMath.maxZoomResolutionFactor)
        XCTAssertEqual(zoomed.target, .fit(width: 1152, height: 1536))

        let coverImage = try await pipeline.image(cover)
        let pageImage = try await pipeline.image(page)
        let zoomedImage = try await pipeline.image(zoomed)
        let originalImage = try await pipeline.image(ImageRequest(url: pageURL, target: .original))

        guard case .fit(let coverW, let coverH) = cover.target else {
            return XCTFail("a cover asked for \(cover.target)")
        }
        let coverPx = Self.pixelSize(coverImage)
        XCTAssertLessThanOrEqual(max(coverPx.width, coverPx.height), CGFloat(max(coverW, coverH)))
        XCTAssertLessThan(coverPx.height, 512, "a cover decoded at page size")
        XCTAssertEqual(Self.pixelSize(pageImage), CGSize(width: 384, height: 512))
        XCTAssertEqual(Self.pixelSize(zoomedImage), CGSize(width: 1152, height: 1536))
        XCTAssertEqual(Self.pixelSize(originalImage), CGSize(width: 2400, height: 3200))
        for image in [coverImage, pageImage, zoomedImage, originalImage] {
            XCTAssertEqual(image.sourcePixelSize, CGSize(width: 2400, height: 3200))
            XCTAssertEqual(image.image.scale, 1)
        }
    }

    /// `trim` deletes least-recently-used entries first, by modification
    /// date — set explicitly here, so neither the file system's time
    /// granularity nor the speed of the writes decides the order. A read
    /// is a use: it moves its entry to the back of the line.
    func testTrimDeletesLeastRecentlyUsedFirst() throws {
        let gate = ImageDiskGeneration()
        let disk = self.disk
        let urls = try (0..<3).map { try Self.pageURL("lru/\($0).png") }
        let bytes = Data(repeating: 7, count: 10_000)
        let fm = FileManager.default
        func store() throws {
            for url in urls {
                XCTAssertTrue(disk.write(bytes, etag: nil, validatedAt: Date(), for: url,
                                         generation: gate.current, gate: gate))
            }
            // urls[0] is the oldest, urls[2] the newest.
            for (url, seconds) in zip(urls, [100.0, 200.0, 300.0]) {
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)],
                                     ofItemAtPath: disk.fileURL(for: url).path)
            }
        }
        func kept() -> [Bool] {
            urls.map { fm.fileExists(atPath: disk.fileURL(for: $0).path) }
        }

        try store()
        // Just over the limit, trimmed back to the limit: one entry goes.
        let total = ImageDiskCache.totalSize(root: diskRoot)
        ImageDiskCache.trim(root: diskRoot, limit: total - 1, targetFraction: 1, gate: gate)
        XCTAssertEqual(kept(), [false, true, true], "the oldest entry did not go first")

        try store()
        _ = disk.read(urls[0])
        ImageDiskCache.trim(root: diskRoot, limit: total - 1, targetFraction: 1, gate: gate)
        XCTAssertEqual(kept(), [true, false, true], "a read did not count as a use")

        // Under the limit nothing is touched.
        try store()
        ImageDiskCache.trim(root: diskRoot, limit: total, targetFraction: 0.1, gate: gate)
        XCTAssertEqual(kept(), [true, true, true])
    }

    /// A trim that listed the cache before a clear does not delete what was
    /// written after it at the same path (same URL, fetched again).
    func testTrimDoesNotDeleteWhatWasWrittenAfterAClear() throws {
        let gate = ImageDiskGeneration()
        let disk = self.disk
        let root = diskRoot
        let url = try Self.pageURL("trim/a.png")
        let bytes = Data(repeating: 7, count: 10_000)
        XCTAssertTrue(disk.write(bytes, etag: nil, validatedAt: Date(), for: url,
                                 generation: gate.current, gate: gate))
        let total = ImageDiskCache.totalSize(root: root)
        ImageDiskCache.trim(root: root, limit: total - 1, targetFraction: 0, gate: gate,
                            willRemove: { _ in
            ImageDiskCache.clear(root: root, gate: gate)
            XCTAssertTrue(disk.write(bytes, etag: nil, validatedAt: Date(), for: url,
                                     generation: gate.current, gate: gate))
        })
        XCTAssertNotNil(disk.read(url), "the old trim deleted a file written after the clear")
    }

    /// A trim does not delete bytes a revalidation put at the path after
    /// the listing: they are another file than the one listed.
    func testTrimKeepsBytesReplacedAfterItListedThem() throws {
        let gate = ImageDiskGeneration()
        let disk = self.disk
        let root = diskRoot
        let url = try Self.pageURL("trim/b.png")
        XCTAssertTrue(disk.write(Data(repeating: 7, count: 10_000), etag: nil,
                                 validatedAt: Date(), for: url,
                                 generation: gate.current, gate: gate))
        let total = ImageDiskCache.totalSize(root: root)
        let fresh = Data(repeating: 9, count: 10_000)
        ImageDiskCache.trim(root: root, limit: total - 1, targetFraction: 0, gate: gate,
                            willRemove: { _ in
            XCTAssertTrue(disk.write(fresh, etag: "v2", validatedAt: Date(), for: url,
                                     generation: gate.current, gate: gate))
        })
        XCTAssertEqual(disk.read(url)?.data, fresh)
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

    /// What the device has of a URL, without a request — not even the
    /// conditional one that bytes this old would get when shown.
    func testBytesOnTheDeviceAreReadWithoutTheNetwork() async throws {
        let downloaded = try Self.pageURL("a/1.png"), old = try Self.pageURL("a/2.png")
        let absent = try Self.pageURL("a/3.png")
        let file = root.appendingPathComponent("download.png")
        let saved = Self.makePNG(width: 4, height: 6), cached = Self.makePNG(width: 6, height: 4)
        try saved.write(to: file)
        seedDisk(cached, etag: "\"v1\"", age: 30 * Self.day, url: old)

        let calls = Counter()
        let pipeline = makePipeline()
        let unconfigured = await pipeline.localBytes(for: old)
        XCTAssertNil(unconfigured, "no account, no bytes")
        pipeline.configure(ImagePipeline.Configuration(
            scope: "h|a@x",
            fetch: { _, _ in calls.increment(); return .notModified },
            offlineFile: { url in
                // The second one names a file that is not there.
                url == absent ? file.appendingPathExtension("gone") : url == downloaded ? file : nil
            }))
        let first = await pipeline.localBytes(for: downloaded)
        let second = await pipeline.localBytes(for: old)
        let third = await pipeline.localBytes(for: absent)
        XCTAssertEqual(first, saved)
        XCTAssertEqual(second, cached)
        XCTAssertNil(third)
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(calls.value, 0)

        // The very same bytes are re-checked once they are loaded to be shown.
        _ = try await pipeline.image(ImageRequest(url: old, target: .original))
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(calls.value, 1)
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

    /// The page ratios (paths of pages viewed, not per account) go with a
    /// cache clear and with a logout: they outlived both, file included.
    func testCacheClearAndLogoutForgetPageRatios() async throws {
        let file = root.appendingPathComponent("ratios-clear.json")
        let url = try Self.pageURL("a/3.png")
        let pipeline = ImagePipeline(diskRoot: diskRoot, memoryLimitBytes: 64 * 1024 * 1024,
                                     aspectRatioFile: file)
        pipeline.recordPixelSize(CGSize(width: 20, height: 40), for: url,
                                 generation: pipeline.aspectRatioGeneration)
        XCTAssertNotNil(pipeline.aspectRatio(for: url))
        await pipeline.clearDiskCache()
        XCTAssertNil(pipeline.aspectRatio(for: url), "a cache clear forgets the ratios")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        pipeline.recordPixelSize(CGSize(width: 20, height: 40), for: url,
                                 generation: pipeline.aspectRatioGeneration)
        XCTAssertNotNil(pipeline.aspectRatio(for: url))
        pipeline.reset()
        XCTAssertNil(pipeline.aspectRatio(for: url), "a logout forgets them too")
        try? await Task.sleep(for: AspectRatioStore.saveDelay + .milliseconds(300))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                       "a save scheduled before the logout writes nothing")
    }

    /// A decode that began before a clear records nothing after it (the
    /// cleared file came back with the page's path), and switching to
    /// another scope forgets the ratios like a logout.
    func testRatiosFromBeforeAClearAndAnotherScopeAreDropped() throws {
        let file = root.appendingPathComponent("ratios-gen.json")
        let url = try Self.pageURL("a/4.png")
        let store = AspectRatioStore(fileURL: file)
        store.loadNow()
        let before = store.generation
        store.removeAll()
        store.record(pixelSize: CGSize(width: 10, height: 20), for: url, generation: before)
        XCTAssertNil(store.ratio(for: url), "measured before the clear: dropped")
        store.record(pixelSize: CGSize(width: 10, height: 20), for: url,
                     generation: store.generation)
        XCTAssertEqual(store.ratio(for: url), 0.5)

        let pipeline = ImagePipeline(diskRoot: diskRoot, memoryLimitBytes: 64 * 1024 * 1024,
                                     aspectRatioFile: nil)
        pipeline.configure(Self.config(scope: "h|a@x", fetch: { _ in Data() }))
        pipeline.recordPixelSize(CGSize(width: 10, height: 20), for: url,
                                 generation: pipeline.aspectRatioGeneration)
        pipeline.configure(Self.config(scope: "h|a@x", fetch: { _ in Data() }))
        XCTAssertNotNil(pipeline.aspectRatio(for: url), "the same scope keeps them")
        pipeline.configure(Self.config(scope: "other|b@y", fetch: { _ in Data() }))
        XCTAssertNil(pipeline.aspectRatio(for: url), "another scope forgets them")

        // Sizes from a listing asked before a clear land after it: dropped.
        let asked = pipeline.aspectRatioGeneration
        pipeline.configure(Self.config(scope: "third|c@z", fetch: { _ in Data() }))
        pipeline.recordPixelSize(CGSize(width: 10, height: 20), for: url, generation: asked)
        XCTAssertNil(pipeline.aspectRatio(for: url), "a listing asked before the switch")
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
    /// Network bytes are the last source: the failure is final, with one
    /// fetch.
    func testUndecodableBytesFailAndAreNotStored() async throws {
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in
            calls.increment()
            return Data("<html>proxy error</html>".utf8)
        }))
        do {
            _ = try await pipeline.image(ImageRequest(
                url: try Self.pageURL("a/bad.png"), target: .original))
            XCTFail("expected decodeFailed")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .decodeFailed)
        }
        XCTAssertEqual(calls.value, 1)
        await pipeline.drainBackgroundWorkForTesting()
        let bytes = await pipeline.diskUsageBytes()
        XCTAssertEqual(bytes, 0)
    }

    // MARK: - Bytes on this device that do not decode

    /// What a broken copy looks like: neither ImageIO nor UIKit reads it.
    private static let garbage = Data("not an image".utf8)

    /// A byte-cache entry that does not decode (bit rot, a bad write) is
    /// not served again: the server is asked once, its bytes replace the
    /// entry, and the next load needs no fetch.
    func testUndecodableDiskBytesAreReplacedFromTheNetworkOnce() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let url = try Self.pageURL("a/1.png")
        seedDisk(Self.garbage, etag: nil, age: 0, url: url)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in calls.increment(); return png }))
        let request = ImageRequest(url: url, target: .original)
        let image = try await pipeline.image(request)
        XCTAssertEqual(image.sourcePixelSize, CGSize(width: 40, height: 60))
        XCTAssertEqual(calls.value, 1)
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(disk.read(url)?.data, png, "the fetched bytes did not replace the entry")

        pipeline.clearMemory()
        _ = try await pipeline.image(request)
        XCTAssertEqual(calls.value, 1, "the repaired entry did not serve the next load")
    }

    /// The broken entry goes even when the server cannot answer, so the
    /// next try (再読み込み) fetches instead of failing on it again.
    func testUndecodableDiskBytesAreDroppedWhileTheServerIsDown() async throws {
        let url = try Self.pageURL("a/1.png")
        seedDisk(Self.garbage, etag: nil, age: 0, url: url)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { _ in
            calls.increment()
            throw URLError(.notConnectedToInternet)
        }))
        do {
            _ = try await pipeline.image(ImageRequest(url: url, target: .original))
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .unavailable(status: nil))
        }
        XCTAssertEqual(calls.value, 1)
        XCTAssertNil(disk.read(url), "the undecodable entry is still cached")
    }

    /// A downloaded page that does not decode is the user's download: it
    /// stays as it is. The page is shown from the server's bytes (cached
    /// like any fetch), and the next load finds them in the byte cache.
    func testUndecodableOfflineFileFallsBackAndIsKept() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let file = root.appendingPathComponent("offline-page.png")
        try Self.garbage.write(to: file)
        let calls = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(
            fetch: { _ in calls.increment(); return png },
            offlineFile: { _ in file }))
        let url = try Self.pageURL("a/1.png")
        let request = ImageRequest(url: url, target: .original)
        let image = try await pipeline.image(request)
        XCTAssertEqual(image.sourcePixelSize, CGSize(width: 40, height: 60))
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(try Data(contentsOf: file), Self.garbage, "the download was touched")

        await pipeline.drainBackgroundWorkForTesting()
        pipeline.clearMemory()
        _ = try await pipeline.image(request)
        XCTAssertEqual(calls.value, 1, "the byte cache was not asked after the download")
        XCTAssertEqual(try Data(contentsOf: file), Self.garbage)
    }

    /// A load called off while it asks the server again stops there: the
    /// caller gets `.cancelled` and nothing is fetched a second time.
    func testCancelledRefetchIsNotRetried() async throws {
        let png = Self.makePNG(width: 4, height: 6)
        let url = try Self.pageURL("a/1.png")
        seedDisk(Self.garbage, etag: nil, age: 0, url: url)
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
        let caller = Task { try await pipeline.image(ImageRequest(url: url, target: .original)) }
        let started = await waitUntil { calls.value == 1 }
        XCTAssertTrue(started, "the broken entry did not send the load to the server")
        XCTAssertNil(disk.read(url))
        caller.cancel()
        do {
            _ = try await caller.value
            XCTFail("a cancelled load returned an image")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .cancelled)
        }
        let aborted = await waitUntil { fetchCancelled.value == 1 }
        XCTAssertTrue(aborted)
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(calls.value, 1)
    }

    /// A JPEG cut off before its first scan (SOS) and closed with EOI — a
    /// body that ends inside its header. ImageIO knows the type, so it
    /// passes `looksLikeImage` and is cached like any fetch, but there is
    /// no picture in it to decode.
    static func headerOnlyJPEG() throws -> Data {
        let bytes = [UInt8](try makeJPEG(width: 16, height: 16, orientation: 1))
        let sos = try XCTUnwrap(bytes.indices.dropLast().first {
            bytes[$0] == 0xFF && bytes[$0 + 1] == 0xDA
        }, "no SOS marker")
        return Data(bytes[..<sos] + [0xFF, 0xD9])
    }

    /// A page of an earlier day whose bytes on the device do not decode:
    /// the request that confirms them is one of its two.
    func testConfirmingAnUndecodablePageIsOneOfItsTwoRequests() async throws {
        let broken = try Self.headerOnlyJPEG()
        let url = try Self.pageURL("a/broken.jpg")
        seedDisk(broken, etag: "\"b1\"", age: 2 * Self.day, url: url)
        let asked = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            asked.increment()
            return etag == nil ? .data(broken, etag: "\"b1\"") : .notModified
        }))
        let request = ImageRequest(url: url, target: .fit(width: 64, height: 64))
        for _ in 1...3 {
            _ = try? await pipeline.image(request)
            await pipeline.drainBackgroundWorkForTesting()
            _ = pipeline.allowsSecondAsk(for: url)
        }
        XCTAssertEqual(asked.value, 2)
    }

    /// 再読み込み a day later, when the bytes on the device are due to be
    /// confirmed: its one request fetches the page, so a mended file shows.
    func testRetryOfAnOldUndecodablePageFetchesIt() async throws {
        let broken = try Self.headerOnlyJPEG()
        let mended = Self.makePNG(width: 8, height: 8)
        let url = try Self.pageURL("a/broken.jpg")
        let asked = OSAllocatedUnfairLock<[String?]>(initialState: [])
        let isMended = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            asked.withLock { $0.append(etag) }
            return isMended.value == 0 ? .data(broken, etag: "\"b1\"")
                                       : .data(mended, etag: "\"b2\"")
        }))
        let request = ImageRequest(url: url, target: .fit(width: 64, height: 64))
        for _ in 1...2 {
            _ = try? await pipeline.image(request)
            _ = pipeline.allowsSecondAsk(for: url)
            await pipeline.drainBackgroundWorkForTesting()
        }
        XCTAssertEqual(asked.withLock { $0 }, [nil, nil])

        seedDisk(broken, etag: "\"b1\"", age: 2 * Self.day, url: url)
        isMended.increment()
        pipeline.forgetUndecodable(url)
        _ = try await pipeline.image(request)
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(asked.withLock { $0 }, [nil, nil, nil])
    }

    /// Only pages are given up on: nothing starts a cover's count over, so
    /// one that failed twice would stay away until the app is started again.
    func testCoversAreNotCountedAsPages() async throws {
        let png = Self.makePNG(width: 8, height: 8)
        let covers = Counter(), pages = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.config(fetch: { url in
            if url.path.hasPrefix("/thumb/") {
                covers.increment()
                if covers.value == 4 { return png }
            } else {
                pages.increment()
            }
            throw APIError.status(404)
        }))
        let cover = ImageRequest(url: try XCTUnwrap(
            URL(string: "https://x.example/thumb/a/1.png?w=400")), target: .original)
        let page = ImageRequest(url: try Self.pageURL("a/1.png"), target: .original)
        for request in [cover, page] {
            for attempt in 1...3 {
                do {
                    _ = try await pipeline.image(request)
                    XCTFail("attempt \(attempt) loaded")
                } catch {
                    XCTAssertEqual(error as? ImagePipelineError, .unavailable(status: 404),
                                   "\(request.url) attempt \(attempt)")
                }
            }
        }
        XCTAssertEqual(covers.value, 3)
        XCTAssertEqual(pages.value, 2)
        _ = try await pipeline.image(cover)
        XCTAssertEqual(covers.value, 4)
    }

    /// The server's own bytes look like an image but do not decode. They
    /// are cached like any fetch; a later load (the reader prefetches the
    /// page on every landing near it) that finds those very bytes on disk
    /// fails there instead of deleting them and downloading them again.
    func testUndecodableServerBytesAreNotFetchedAgainOnEveryLoad() async throws {
        let broken = try Self.headerOnlyJPEG()
        XCTAssertTrue(ImageDecoder.looksLikeImage(broken), "the fixture must pass the header sniff")
        XCTAssertThrowsError(try ImageDecoder.decode(broken, target: .original) { _ in },
                             "the fixture must not decode")
        let url = try Self.pageURL("a/broken.jpg")
        let plain = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            if etag == nil { plain.increment() }
            return .data(broken, etag: "\"b1\"")
        }))
        let request = ImageRequest(url: url, target: .fit(width: 64, height: 64))
        for attempt in 1...3 {
            do {
                _ = try await pipeline.image(request, priority: .low)
                XCTFail("attempt \(attempt) decoded")
            } catch {
                XCTAssertEqual(error as? ImagePipelineError, .decodeFailed, "attempt \(attempt)")
            }
            await pipeline.drainBackgroundWorkForTesting()
        }
        XCTAssertEqual(plain.value, 1, "the server's undecodable bytes were downloaded again")
        XCTAssertEqual(disk.read(url)?.data, broken, "the cached copy of the server's bytes went")

        // 再読み込み: the user asks for the page again, so the server is
        // asked once more (it may have fixed the file) — once.
        pipeline.forgetUndecodable(url)
        do {
            _ = try await pipeline.image(request)
            XCTFail("the retry decoded")
        } catch {
            XCTAssertEqual(error as? ImagePipelineError, .decodeFailed)
        }
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(plain.value, 2, "再読み込み did not ask the server again")
        _ = try? await pipeline.image(request, priority: .low)
        XCTAssertEqual(plain.value, 2, "the bytes the retry got were downloaded again")
    }

    /// The mark is for the server's bytes under their ETag. A cached copy
    /// under another ETag (the server replaced the file since) that does
    /// not decode is still deleted and fetched again.
    func testUndecodableServerBytesAreMarkedPerETag() async throws {
        let broken = try Self.headerOnlyJPEG()
        let png = Self.makePNG(width: 40, height: 60)
        let url = try Self.pageURL("a/fixed.jpg")
        let plain = Counter()
        let served = Box<(Data, String)>((broken, "\"b1\""))
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            if etag == nil { plain.increment() }
            let (data, tag) = served.value
            return .data(data, etag: tag)
        }))
        let request = ImageRequest(url: url, target: .original)
        _ = try? await pipeline.image(request)
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(plain.value, 1)

        // The server's file was replaced, and the copy of the new version
        // that reached the disk is broken (a bad write).
        served.value = (png, "\"b2\"")
        seedDisk(Self.garbage, etag: "\"b2\"", age: 0, url: url)
        let image = try await pipeline.image(request)
        XCTAssertEqual(image.sourcePixelSize, CGSize(width: 40, height: 60))
        XCTAssertEqual(plain.value, 2, "a broken copy of another version was not fetched again")
    }

    /// The entry is deleted only while it still holds the bytes that
    /// failed: bytes a revalidation wrote in the meantime stay.
    func testRemoveIfUnchangedKeepsReplacedBytes() throws {
        let gate = ImageDiskGeneration()
        let disk = self.disk
        let url = try Self.pageURL("a/1.png")
        let png = Self.makePNG(width: 4, height: 6)
        XCTAssertTrue(disk.write(png, etag: "\"e2\"", validatedAt: Date(), for: url,
                                 generation: gate.current, gate: gate))
        XCTAssertFalse(disk.removeIfUnchanged(url, expected: Self.garbage,
                                              generation: gate.current, gate: gate))
        XCTAssertEqual(disk.read(url)?.data, png, "replaced bytes were deleted")
        let before = gate.current
        ImageDiskCache.clear(root: diskRoot, gate: gate)
        XCTAssertTrue(disk.write(png, etag: nil, validatedAt: Date(), for: url,
                                 generation: gate.current, gate: gate))
        XCTAssertFalse(disk.removeIfUnchanged(url, expected: png, generation: before, gate: gate),
                       "a removal from before a clear went through")
        XCTAssertTrue(disk.removeIfUnchanged(url, expected: png,
                                             generation: gate.current, gate: gate))
        XCTAssertNil(disk.read(url))
        XCTAssertFalse(disk.removeIfUnchanged(url, expected: png,
                                              generation: gate.current, gate: gate))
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

    // MARK: - ETag revalidation

    /// The disk cache keeps the server's ETag and the time the bytes were
    /// last confirmed; a file without them (older format) reads as bytes
    /// with no ETag.
    func testDiskCacheKeepsETagAndValidationTime() throws {
        let gate = ImageDiskGeneration()
        let disk = ImageDiskCache(root: diskRoot, scope: "h|a@x")
        let url = try Self.pageURL("a/1.png")
        let png = Self.makePNG(width: 4, height: 6)
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(disk.write(png, etag: "\"e1\"", validatedAt: fetchedAt, for: url,
                                 generation: gate.current, gate: gate))
        let entry = try XCTUnwrap(disk.read(url))
        XCTAssertEqual(entry.data, png)
        XCTAssertEqual(entry.etag, "\"e1\"")
        XCTAssertEqual(try XCTUnwrap(entry.validatedAt).timeIntervalSince1970,
                       fetchedAt.timeIntervalSince1970, accuracy: 0.001)

        let later = fetchedAt.addingTimeInterval(Self.day)
        XCTAssertTrue(disk.markValidated(url, at: later, generation: gate.current, gate: gate))
        let validated = try XCTUnwrap(disk.read(url))
        XCTAssertEqual(validated.data, png)
        XCTAssertEqual(validated.etag, "\"e1\"")
        XCTAssertEqual(try XCTUnwrap(validated.validatedAt).timeIntervalSince1970,
                       later.timeIntervalSince1970, accuracy: 0.001)

        let legacy = try Self.pageURL("a/legacy.png")
        try FileManager.default.createDirectory(at: disk.directory,
                                                withIntermediateDirectories: true)
        try png.write(to: disk.fileURL(for: legacy))
        let plain = try XCTUnwrap(disk.read(legacy))
        XCTAssertEqual(plain.data, png)
        XCTAssertNil(plain.etag)
        XCTAssertNil(plain.validatedAt)
    }

    /// Stale bytes are served from the disk cache at once — the image
    /// arrives while the conditional request is still held — and checked
    /// in the background with their ETag. A 304 moves the stamp forward,
    /// keeps the decode, and a fresh entry is not checked again.
    func testStaleBytesShowAtOnceAndA304RefreshesTheStamp() async throws {
        let disk = self.disk
        let png = Self.makePNG(width: 40, height: 60)
        let url = try Self.pageURL("a/1.png")
        seedDisk(png, etag: "\"e1\"", age: 2 * Self.day, url: url)
        let plain = Counter()
        let conditional = Counter()
        let sentETag = Box<String?>(nil)
        let latch = Latch()
        defer { latch.open() }
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            guard let etag else {
                plain.increment()
                return .data(png, etag: "\"e1\"")
            }
            sentETag.value = etag
            conditional.increment()
            await latch.wait()
            return .notModified
        }))
        let request = ImageRequest(url: url, target: .original)
        // Should the load ever wait for the revalidation, the test fails
        // below instead of hanging.
        Task.detached {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            latch.open()
        }
        let image = try await pipeline.image(request)
        XCTAssertFalse(latch.isOpen, "the load waited for the conditional request")
        XCTAssertEqual(image.sourcePixelSize, CGSize(width: 40, height: 60))
        XCTAssertEqual(plain.value, 0, "stale bytes must be served, not refetched")
        let started = await waitUntil { conditional.value == 1 }
        XCTAssertTrue(started, "stale bytes were not revalidated")
        XCTAssertEqual(sentETag.value, "\"e1\"")

        latch.open()
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertGreaterThan(disk.read(url)?.validatedAt ?? .distantPast,
                             Date().addingTimeInterval(-60),
                             "a 304 did not move the validation time forward")
        XCTAssertEqual(disk.read(url)?.data, png)
        XCTAssertNotNil(pipeline.cached(request), "a 304 dropped the decode")
        let settled = await pipeline.pendingRevalidationCount
        XCTAssertEqual(settled, 0)

        pipeline.clearMemory()
        _ = try await pipeline.image(request)
        let pending = await pipeline.pendingRevalidationCount
        XCTAssertEqual(pending, 0, "freshly validated bytes were checked again")
        XCTAssertEqual(conditional.value, 1)
        XCTAssertEqual(plain.value, 0)
    }

    /// Changed bytes (a 200 to the conditional request) replace the cached
    /// ones with their new ETag and drop every decode of the old bytes;
    /// the next load decodes the new bytes from disk, without a fetch.
    func testChangedBytesReplaceTheCacheAndDropOldDecodes() async throws {
        let disk = self.disk
        let old = Self.makePNG(width: 40, height: 60)
        let new = Self.makePNG(width: 80, height: 120)
        let url = try Self.pageURL("a/1.png")
        seedDisk(old, etag: "\"e1\"", age: 2 * Self.day, url: url)
        let plain = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            if etag == nil { plain.increment() }
            return .data(new, etag: "\"e2\"")
        }))
        let request = ImageRequest(url: url, target: .original)
        let small = ImageRequest(url: url, target: .fit(width: 20, height: 20))
        let first = try await pipeline.image(request)
        XCTAssertEqual(first.sourcePixelSize, CGSize(width: 40, height: 60),
                       "the cached bytes come first")
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(disk.read(url)?.etag, "\"e2\"",
                       "changed bytes did not replace the cached ones")
        XCTAssertEqual(disk.read(url)?.data, new)
        XCTAssertNil(pipeline.cached(request), "a decode of the old bytes survived")
        XCTAssertNil(pipeline.cached(small))
        XCTAssertNil(pipeline.cachedAnySize(for: url))

        let second = try await pipeline.image(request)
        XCTAssertEqual(second.sourcePixelSize, CGSize(width: 80, height: 120))
        XCTAssertEqual(plain.value, 0, "the new bytes come from the disk cache")
    }

    /// A 200 with the very bytes already cached (the ETag moved, the image
    /// did not) only refreshes the metadata; the decodes stay.
    func testSameBytesUnderANewETagKeepTheDecodes() async throws {
        let disk = self.disk
        let png = Self.makePNG(width: 40, height: 60)
        let url = try Self.pageURL("a/1.png")
        seedDisk(png, etag: "\"e1\"", age: 2 * Self.day, url: url)
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, _ in .data(png, etag: "\"e2\"") }))
        let request = ImageRequest(url: url, target: .original)
        _ = try await pipeline.image(request)
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(disk.read(url)?.etag, "\"e2\"")
        XCTAssertNotNil(pipeline.cached(request), "unchanged bytes dropped the decode")
    }

    /// The user asks what is new (a pull on the shelf): a cover that was
    /// confirmed a minute ago is asked about again, once, and that its bytes
    /// were replaced is told, so the shelf can show the new one.
    @MainActor
    func testACoverIsRecheckedOnceTheUserAsks() async throws {
        let old = Self.makePNG(width: 40, height: 60)
        let new = Self.makePNG(width: 80, height: 120)
        let url = try XCTUnwrap(URL(string: "https://x.example/thumb/a/1.png?w=400"))
        seedDisk(old, etag: "\"e1\"", age: 60, url: url)
        let sent = Box<[String?]>([])
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            sent.value += [etag]
            return .data(new, etag: "\"e2\"")
        }))
        var told: [URL] = []
        let watch = ImageRetry.shared.replaced.sink { told.append($0) }
        defer { watch.cancel() }
        let request = ImageRequest(url: url, target: .original)
        let before = try await pipeline.image(request)
        XCTAssertTrue(pipeline.isCurrent(before, for: url))
        await pipeline.recheck(url)
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(sent.value, [], "nobody asked yet")

        await pipeline.askAgain()
        for _ in 0..<3 {
            await pipeline.recheck(url)
            await pipeline.drainBackgroundWorkForTesting()
        }
        XCTAssertEqual(sent.value, ["\"e1\""])
        let isTold = await eventually { told == [url] }
        XCTAssertTrue(isTold, "\(told)")
        XCTAssertNil(pipeline.cached(request), "a decode of the old bytes survived")
        XCTAssertFalse(pipeline.isCurrent(before, for: url))
        let shown = try await pipeline.image(request)
        XCTAssertEqual(shown.sourcePixelSize, CGSize(width: 80, height: 120))
        XCTAssertTrue(pipeline.isCurrent(shown, for: url))
    }

    /// A cover the server did not answer about is still to be asked about,
    /// the next time it comes on screen.
    func testACoverWithoutAnAnswerIsRecheckedAgain() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let url = try XCTUnwrap(URL(string: "https://x.example/thumb/a/1.png?w=400"))
        seedDisk(png, etag: "\"e1\"", age: 60, url: url)
        let conditional = Counter()
        let pipeline = makePipeline(revalidationBackoff: RevalidationBackoff(base: 0, cap: 0))
        pipeline.configure(Self.conditionalConfig(fetch: { _, _ in
            conditional.increment()
            if conditional.value == 1 { throw URLError(.timedOut) }
            return .notModified
        }))
        await pipeline.askAgain()
        for expected in [1, 2, 2] {
            await pipeline.recheck(url)
            await pipeline.drainBackgroundWorkForTesting()
            XCTAssertEqual(conditional.value, expected)
        }
    }

    /// What is not on the shelf at that moment is asked about when it is
    /// next read from the disk.
    func testBytesReadAfterTheUserAskedAreRechecked() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let url = try Self.pageURL("a/1.png")
        seedDisk(png, etag: "\"e1\"", age: 60, url: url)
        let conditional = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { _, _ in
            conditional.increment()
            return .notModified
        }))
        await pipeline.askAgain()
        for _ in 0..<2 {
            _ = try await pipeline.image(ImageRequest(url: url, target: .original))
            await pipeline.drainBackgroundWorkForTesting()
            pipeline.clearMemory()
        }
        XCTAssertEqual(conditional.value, 1, "once: the answer is newer than the question")
    }

    /// The pause after a server that could not be reached is over when the
    /// user asks.
    func testAskingLiftsThePauseOfTheRevalidation() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let url = try Self.pageURL("a/1.png")
        seedDisk(png, etag: "\"e1\"", age: 2 * Self.day, url: url)
        let conditional = Counter()
        let pipeline = makePipeline(
            revalidationBackoff: RevalidationBackoff(base: 3600, cap: 3600))
        pipeline.configure(Self.conditionalConfig(fetch: { _, _ in
            conditional.increment()
            throw URLError(.timedOut)
        }))
        for count in 1...2 {
            _ = try await pipeline.image(ImageRequest(url: url, target: .original))
            await pipeline.drainBackgroundWorkForTesting()
            pipeline.clearMemory()
            XCTAssertEqual(conditional.value, count)
            await pipeline.askAgain()
        }
    }

    /// While the server cannot be reached, one failed revalidation pauses
    /// all of them: neither another stale image nor the same one sends a
    /// second doomed request. A plain fetch that reaches the server lifts
    /// the pause.
    func testUnreachableServerPausesRevalidation() async throws {
        let png = Self.makePNG(width: 40, height: 60)
        let first = try Self.pageURL("a/1.png")
        let second = try Self.pageURL("a/2.png")
        seedDisk(png, etag: "\"e1\"", age: 2 * Self.day, url: first)
        seedDisk(png, etag: "\"e2\"", age: 2 * Self.day, url: second)
        let conditional = Counter()
        let online = Box(false)
        // An hour-long pause, so a slow host cannot outlast it mid-test.
        let pipeline = makePipeline(
            revalidationBackoff: RevalidationBackoff(base: 3600, cap: 3600))
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            if etag != nil {
                conditional.increment()
                if !online.value { throw URLError(.notConnectedToInternet) }
                return .notModified
            }
            return .data(png, etag: "\"new\"")
        }))
        _ = try await pipeline.image(ImageRequest(url: first, target: .original))
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(conditional.value, 1)

        _ = try await pipeline.image(ImageRequest(url: second, target: .original))
        pipeline.clearMemory()
        _ = try await pipeline.image(ImageRequest(url: first, target: .original))
        let pending = await pipeline.pendingRevalidationCount
        XCTAssertEqual(pending, 0, "a revalidation started while paused")
        XCTAssertEqual(conditional.value, 1, "the unreachable server was asked again")

        // Back online: a plain fetch gets through, and re-checks resume.
        online.value = true
        _ = try await pipeline.image(ImageRequest(url: try Self.pageURL("a/3.png"),
                                                  target: .original))
        pipeline.clearMemory()
        _ = try await pipeline.image(ImageRequest(url: second, target: .original))
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(conditional.value, 2, "revalidation stayed paused after the server answered")
    }

    /// Stale covers read from disk all at once (a launch, a grid filling
    /// up) queue more revalidations than there are slots. When one that
    /// was already out finds the server unreachable, the ones still
    /// waiting for a slot are not sent, and the failures of the ones that
    /// were out together count once — they are the same outage.
    func testQueuedRevalidationsAreNotSentOnceTheServerIsUnreachable() async throws {
        let png = Self.makePNG(width: 4, height: 6)
        let slots = ImagePipeline.revalidationConcurrency
        let urls = try (0..<(slots + 2)).map { try Self.pageURL("queued/\($0).png") }
        for (i, url) in urls.enumerated() {
            seedDisk(png, etag: "\"e\(i)\"", age: 2 * Self.day, url: url)
        }
        let conditional = Counter()
        let latch = Latch()
        defer { latch.open() }
        // An hour-long pause, so a slow host cannot outlast it mid-test.
        let pipeline = makePipeline(
            revalidationBackoff: RevalidationBackoff(base: 3600, cap: 4 * 3600))
        pipeline.configure(Self.conditionalConfig(fetch: { _, etag in
            guard etag != nil else { return .data(png, etag: "\"new\"") }
            conditional.increment()
            await latch.wait()
            throw URLError(.notConnectedToInternet)
        }))
        for url in urls {
            _ = try await pipeline.image(ImageRequest(url: url, target: .original))
        }
        let queued = await pipeline.pendingRevalidationCount
        XCTAssertEqual(queued, urls.count, "every stale cover should have queued a revalidation")
        let out = await waitUntil { conditional.value == slots }
        XCTAssertTrue(out, "the first revalidations never went out")

        latch.open()
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(conditional.value, slots,
                       "a revalidation that waited for its slot was sent after the server was unreachable")
        let backoff = await pipeline.revalidationBackoffForTesting
        XCTAssertEqual(backoff.failures, 1, "failures that were out together lengthened the pause twice")
        XCTAssertFalse(backoff.allows(at: Date()))
    }

    /// A 404 to the conditional request is the server's answer about that
    /// image, not an outage: the cached bytes stay, the image is not asked
    /// about again for an interval, and other images keep revalidating.
    func testNotFoundKeepsBytesWithoutPausingOthers() async throws {
        let disk = self.disk
        let png = Self.makePNG(width: 40, height: 60)
        let gone = try Self.pageURL("a/gone.png")
        let other = try Self.pageURL("a/other.png")
        seedDisk(png, etag: "\"g\"", age: 2 * Self.day, url: gone)
        seedDisk(png, etag: "\"o\"", age: 2 * Self.day, url: other)
        let conditional = Counter()
        let pipeline = makePipeline()
        pipeline.configure(Self.conditionalConfig(fetch: { url, etag in
            guard etag != nil else { return .data(png, etag: nil) }
            conditional.increment()
            if url.lastPathComponent == "gone.png" { throw APIError.status(404) }
            return .notModified
        }))
        _ = try await pipeline.image(ImageRequest(url: gone, target: .original))
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertGreaterThan(disk.read(gone)?.validatedAt ?? .distantPast,
                             Date().addingTimeInterval(-60),
                             "a 404 left the bytes due for another check")
        XCTAssertEqual(disk.read(gone)?.data, png)

        _ = try await pipeline.image(ImageRequest(url: other, target: .original))
        await pipeline.drainBackgroundWorkForTesting()
        XCTAssertEqual(conditional.value, 2, "a 404 paused revalidation of other images")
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
