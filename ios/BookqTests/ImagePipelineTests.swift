import XCTest
import UIKit
@testable import Bookq

/// Media pipeline behavior: memory reuse, byte warming, persistent disk
/// reuse, offline precedence, prefetch replacement, and cache validation.
@MainActor
final class ImagePipelineTests: XCTestCase {
    /// 32x32 opaque PNG — large enough for UIKit's display preparation path
    /// to exercise a real decode in simulator tests.
    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAOUlEQVR4nO3RQQ0AQAjEwOXU4D8IPAnlw68jYElKTXcuvdP1eGDBHyATIRMhEyETIRMhEyETIROFfN/nAUTFOdz1AAAAAElFTkSuQmCC")!

    private actor FetchStub {
        typealias Handler = @Sendable (URL, String?) async throws -> ImageFetchResult
        private var handler: Handler
        private var recorded: [(url: String, validator: String?)] = []

        init(handler: @escaping Handler) { self.handler = handler }

        func setHandler(_ handler: @escaping Handler) { self.handler = handler }

        func fetch(_ url: URL, validator: String?) async throws -> ImageFetchResult {
            recorded.append((url.absoluteString, validator))
            return try await handler(url, validator)
        }

        var count: Int { recorded.count }
        var calls: [(url: String, validator: String?)] { recorded }
    }

    private func tempRoot(_ name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("bookq-image-pipeline-tests-\(name)", isDirectory: true)
    }

    private func makePipeline(
        root: URL,
        stub: FetchStub,
        revalidateAfter: TimeInterval = 24 * 60 * 60,
        networkLimit: Int = 4,
        offlineResolver: (@Sendable (URL) -> URL?)? = nil
    ) -> ImagePipeline {
        let pipeline = ImagePipeline(
            diskRoot: root,
            revalidateAfter: revalidateAfter,
            networkLimit: networkLimit)
        pipeline.configure(
            scope: "test-scope",
            fetcher: { url, validator in try await stub.fetch(url, validator: validator) },
            offlineResolver: offlineResolver)
        return pipeline
    }

    private func pngData(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height), format: format
        ).pngData { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func request(_ path: String,
                         purpose: ImageRequest.Purpose = .pageFull,
                         variantWidth: Int? = nil) -> ImageRequest {
        ImageRequest(url: URL(string: "https://example.test/view/\(path)")!,
                     purpose: purpose, variantWidth: variantWidth)
    }

    private func waitUntil(
        timeout: TimeInterval = 1.5,
        _ condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await condition()
    }

    func testMemoryReuseFetchesOnce() async {
        let png = self.png
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")

        let first = await pipeline.load(req)
        let second = await pipeline.load(req)

        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        let count = await stub.count
        XCTAssertEqual(count, 1)
    }

    func testConcurrentLoadsDeduplicateNetworkFetch() async {
        let png = self.png
        let stub = FetchStub { _, _ in
            try? await Task.sleep(nanoseconds: 150_000_000)
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")

        async let first = pipeline.load(req)
        async let second = pipeline.load(req)
        let (img1, img2) = await (first, second)

        XCTAssertNotNil(img1)
        XCTAssertNotNil(img2)
        let count = await stub.count
        XCTAssertEqual(count, 1)
    }

    func testWarmStoresBytesWithoutDecodedMemoryImage() async {
        let png = self.png
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")

        await pipeline.warm(req)
        XCTAssertNil(pipeline.cachedImage(for: req),
                     "byte-only warmup must not allocate decoded page memory")
        let img = await pipeline.load(req)

        XCTAssertNotNil(img)
        let count = await stub.count
        XCTAssertEqual(count, 1, "warm bytes should satisfy the later decode")
    }

    func testDiskReuseAcrossPipelineInstances() async {
        let png = self.png
        let root = tempRoot()
        let firstStub = FetchStub { _, _ in .data(png, etag: nil) }
        let first = makePipeline(root: root, stub: firstStub)
        let req = request("a/1.png")
        let firstImage = await first.load(req)
        XCTAssertNotNil(firstImage)

        let secondStub = FetchStub { _, _ in
            XCTFail("second pipeline must not refetch warm disk bytes")
            return .data(png, etag: nil)
        }
        let second = makePipeline(root: root, stub: secondStub)
        let img = await second.load(req)

        XCTAssertNotNil(img)
        let count = await secondStub.count
        XCTAssertEqual(count, 0)
    }

    func testClearInvalidatesInFlightEpoch() async {
        let png = self.png
        let stub = FetchStub { _, _ in
            try? await Task.sleep(nanoseconds: 200_000_000)
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")

        async let pending = pipeline.load(req)
        try? await Task.sleep(nanoseconds: 50_000_000)
        pipeline.clearMemoryAndInFlight()
        let stale = await pending

        XCTAssertNil(stale, "stale fetch must not become the new epoch's image")
        XCTAssertNil(pipeline.cachedImage(for: req))
    }



    /// Measurement/manual cache clearing must be cold immediately, not merely
    /// after physical directory removal eventually finishes. The pipeline's
    /// synchronous disk-generation bump makes pre-clear bytes unreadable while
    /// the actor empties the same scoped directory.
    func testScopedDiskClearForcesRefetchImmediately() async {
        let png = self.png
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")
        let first = await pipeline.load(req)
        XCTAssertNotNil(first)

        pipeline.clearMemoryInFlightAndScopedDisk()
        let second = await pipeline.load(req)

        XCTAssertNotNil(second)
        let count = await stub.count
        XCTAssertEqual(count, 2,
                       "memory+disk measurement clear must make the next load cold")
    }


    /// Cache generations are scoped like the directories themselves. Clearing
    /// one account/server must neither delete nor permanently mask another
    /// scope's warm bytes when the user switches back.
    func testScopedDiskClearDoesNotMaskOtherScope() async {
        let png = self.png
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let reqA = request("a/1.png")
        let reqB = request("b/1.png")
        let reconfigure: (String) -> Void = { scope in
            pipeline.configure(
                scope: scope,
                fetcher: { url, validator in try await stub.fetch(url, validator: validator) },
                offlineResolver: nil)
        }

        let initialA = await pipeline.load(reqA)
        XCTAssertNotNil(initialA)
        reconfigure("other-scope")
        let initialB = await pipeline.load(reqB)
        XCTAssertNotNil(initialB)

        reconfigure("test-scope")
        await pipeline.clearMemoryInFlightAndScopedDiskAndWait()
        let clearedA = await pipeline.load(reqA)
        XCTAssertNotNil(clearedA)

        reconfigure("other-scope")
        let warmB = await pipeline.load(reqB)
        XCTAssertNotNil(warmB)
        let calls = await stub.calls
        XCTAssertEqual(calls.filter { $0.url == reqA.url.absoluteString }.count, 2)
        XCTAssertEqual(calls.filter { $0.url == reqB.url.absoluteString }.count, 1,
                       "clearing scope A must not mask scope B's disk entry")
    }

    func testScopedDiskUsageDropsToZeroAfterUserCacheClear() async {
        let png = self.png
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")
        let loaded = await pipeline.load(req)
        XCTAssertNotNil(loaded)
        let populated = await pipeline.scopedDiskUsageBytes()
        XCTAssertGreaterThan(populated, 0)

        await pipeline.clearMemoryInFlightAndScopedDiskAndWait()
        let cleared = await pipeline.scopedDiskUsageBytes()
        XCTAssertEqual(cleared, 0)
    }

    /// A byte-perfect HTTP 200 can still be undecodable (truncated/corrupt
    /// library file). Persisting it must not poison later retries: once
    /// decode fails, the same cached bytes are removed and the next load is
    /// allowed to reach the repaired server response.
    func testUndecodableCachedBytesAreEvictedAndRefetched() async {
        let png = self.png
        let corrupt = Data("not an image".utf8)
        let stub = FetchStub { _, _ in .data(corrupt, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")

        let first = await pipeline.load(req)
        XCTAssertNil(first)
        await stub.setHandler { _, _ in .data(png, etag: nil) }
        let second = await pipeline.load(req)

        XCTAssertNotNil(second)
        let count = await stub.count
        XCTAssertEqual(count, 2, "repaired bytes must be refetched instead of reusing the corrupt disk entry")
    }

    /// Prefetch is byte-only, so corruption is often discovered only when a
    /// visible page decodes. The same eviction rule applies to bytes a
    /// corridor warming pass placed on disk.
    func testPrefetchedUndecodableBytesAreEvictedAndRefetched() async {
        let png = self.png
        let corrupt = Data([0, 1, 2, 3])
        let stub = FetchStub { _, _ in .data(corrupt, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let req = request("a/1.png")

        await pipeline.warm(req)
        await stub.setHandler { _, _ in .data(png, etag: nil) }
        let first = await pipeline.load(req)
        XCTAssertNil(first)
        let second = await pipeline.load(req)

        XCTAssertNotNil(second)
        let count = await stub.count
        XCTAssertEqual(count, 2)
    }

    func testDiskStoreFailureStillReturnsNetworkImage() async throws {
        let png = self.png
        let parent = tempRoot()
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: true)
        let fileBackedRoot = parent.appendingPathComponent("not-a-directory")
        try Data([0]).write(to: fileBackedRoot)
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: fileBackedRoot, stub: stub)
        let req = request("a/1.png")

        let img = await pipeline.load(req)

        XCTAssertNotNil(img,
                        "disk persistence is an optimization, never a read failure")
        let second = await pipeline.load(req)
        XCTAssertNotNil(second)
        let count = await stub.count
        XCTAssertEqual(count, 1)
    }

    /// Memory hits are immediate, but an expired validated entry must still
    /// revalidate in the background-awaited load path. A changed server object
    /// is decoded and returned to the visible caller rather than leaving the
    /// old prepared image in memory indefinitely.
    func testStaleMemoryHitRevalidatesAndReturnsReplacedImage() async {
        let firstData = pngData(width: 32, height: 32)
        let secondData = pngData(width: 64, height: 32)
        let stub = FetchStub { _, _ in .data(firstData, etag: "e1") }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, revalidateAfter: 0.02)
        let req = request("a/1.png")
        let first = await pipeline.load(req)
        XCTAssertEqual(first?.size.width, 32)

        try? await Task.sleep(nanoseconds: 40_000_000)
        await stub.setHandler { _, validator in
            XCTAssertEqual(validator, "e1")
            return .data(secondData, etag: "e2")
        }
        let second = await pipeline.load(req)

        XCTAssertEqual(second?.size.width, 64)
        let count = await stub.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(pipeline.priorityTokenCountForTesting(), 0,
                       "one-off .changed decode must not leave a URL priority token")
    }

    /// Multiple visible consumers can reopen the same expired memory entry
    /// together. They share one conditional request; revalidation must not
    /// fan out per cell/page.
    func testConcurrentStaleMemoryHitsCoalesceRevalidation() async {
        let firstData = pngData(width: 32, height: 32)
        let stub = FetchStub { _, _ in .data(firstData, etag: "e1") }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, revalidateAfter: 0.02)
        let req = request("a/1.png")
        let initial = await pipeline.load(req)
        XCTAssertNotNil(initial)

        try? await Task.sleep(nanoseconds: 40_000_000)
        await stub.setHandler { _, validator in
            XCTAssertEqual(validator, "e1")
            try? await Task.sleep(nanoseconds: 80_000_000)
            return .notModified
        }
        async let first = pipeline.load(req)
        async let second = pipeline.load(req)
        let images = await (first, second)

        XCTAssertNotNil(images.0)
        XCTAssertNotNil(images.1)
        let count = await stub.count
        XCTAssertEqual(count, 2)
    }

    /// A 304 proves the memory representation is still current. Validation
    /// time moves forward, so immediately reopening the same image does not
    /// turn into a conditional-request loop.
    func testStaleMemoryHitNotModifiedRefreshesValidationTime() async {
        let firstData = pngData(width: 32, height: 32)
        let stub = FetchStub { _, _ in .data(firstData, etag: "e1") }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, revalidateAfter: 0.2)
        let req = request("a/1.png")
        let initial = await pipeline.load(req)
        XCTAssertNotNil(initial)

        try? await Task.sleep(nanoseconds: 220_000_000)
        await stub.setHandler { _, validator in
            XCTAssertEqual(validator, "e1")
            return .notModified
        }
        let second = await pipeline.load(req)
        XCTAssertEqual(second?.size.width, 32)
        let third = await pipeline.load(req)
        XCTAssertEqual(third?.size.width, 32)

        let count = await stub.count
        XCTAssertEqual(count, 2)
    }

    func testOfflineResolverWinsBeforeNetwork() async throws {
        let png = self.png
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let local = root.appendingPathComponent("offline.png")
        try png.write(to: local)
        let stub = FetchStub { _, _ in
            XCTFail("offline file must satisfy the load without network")
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(
            root: root.appendingPathComponent("cache", isDirectory: true),
            stub: stub,
            offlineResolver: { _ in local })
        let req = request("a/1.png")

        let img = await pipeline.load(req)

        XCTAssertNotNil(img)
        let count = await stub.count
        XCTAssertEqual(count, 0)
    }

    func testPrefetchReplacementDoesNotStartStaleCorridor() async {
        let png = self.png
        let stub = FetchStub { url, _ in
            if url.absoluteString.contains("slow") {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let slow = request("slow/1.png")
        let staleNext = request("slow/2.png")
        let replacement = request("new/1.png")

        pipeline.prefetch([slow, staleNext], namespace: "reader", decode: false)
        try? await Task.sleep(nanoseconds: 50_000_000)
        pipeline.prefetch([replacement], namespace: "reader", decode: false)
        try? await Task.sleep(nanoseconds: 350_000_000)

        let calls = await stub.calls
        XCTAssertTrue(calls.contains { $0.url == slow.url.absoluteString })
        XCTAssertTrue(calls.contains { $0.url == replacement.url.absoluteString })
        XCTAssertFalse(calls.contains { $0.url == staleNext.url.absoluteString },
                       "the replaced generation must not start later queued URLs")
    }


    /// Replacing a prefetch plan must cancel requests that are still waiting
    /// for a network permit; only a transfer that already started continues.
    func testPrefetchReplacementDropsQueuedRequestsBeforeTheyStart() async {
        let png = self.png
        let blockerGate = PipelineTestGate()
        let stub = FetchStub { url, _ in
            if url.absoluteString.contains("blocker") {
                await blockerGate.enterAndWait()
            }
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, networkLimit: 1)
        let blocker = request("blocker.png")
        let stale = request("stale/1.png")
        let staleNext = request("stale/2.png")
        let replacement = request("replacement.png")

        let blockerTask = Task { await pipeline.load(blocker) }
        let blockerStarted = await waitUntil {
            await stub.calls.contains { $0.url == blocker.url.absoluteString }
        }
        XCTAssertTrue(blockerStarted)
        pipeline.prefetch([stale, staleNext], namespace: "reader", decode: false)
        let staleQueued = await waitUntil {
            await pipeline.networkWaitingCountForTesting() >= 1
        }
        XCTAssertTrue(staleQueued)
        pipeline.prefetch([replacement], namespace: "reader", decode: false)
        await blockerGate.release()

        let replacementStarted = await waitUntil {
            await stub.calls.contains { $0.url == replacement.url.absoluteString }
        }
        XCTAssertTrue(replacementStarted)
        _ = await blockerTask.value

        let calls = await stub.calls.map(\.url)
        XCTAssertFalse(calls.contains(stale.url.absoluteString),
                       "queued old-plan request must be removed instead of starting later")
        XCTAssertFalse(calls.contains(staleNext.url.absoluteString))
        XCTAssertTrue(calls.contains(replacement.url.absoluteString))
    }

    /// A transfer that already acquired the network permit must survive
    /// prefetch replacement, persist its bytes, and not be fetched again by a
    /// visible load for that page.
    func testPrefetchReplacementLetsStartedFetchFinishAndAvoidsRefetch() async {
        let png = self.png
        let stub = FetchStub { url, _ in
            if url.absoluteString.contains("slow") {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(root: tempRoot(), stub: stub, networkLimit: 2)
        let slow = request("slow/1.png")
        let staleNext = request("slow/2.png")
        let replacement = request("new/1.png")

        pipeline.prefetch([slow, staleNext], namespace: "reader", decode: false)
        let slowStarted = await waitUntil {
            await stub.calls.contains { $0.url == slow.url.absoluteString }
        }
        XCTAssertTrue(slowStarted)
        pipeline.prefetch([replacement], namespace: "reader", decode: false)
        let image = await pipeline.load(slow)
        let replacementLoaded = await waitUntil {
            await stub.calls.contains { $0.url == replacement.url.absoluteString }
        }

        XCTAssertNotNil(image)
        XCTAssertTrue(replacementLoaded)
        let calls = await stub.calls.map(\.url)
        let slowCalls = calls.filter { $0 == slow.url.absoluteString }
        XCTAssertEqual(slowCalls.count, 1,
                       "started fetch must continue and satisfy the visible load")
        XCTAssertFalse(calls.contains(staleNext.url.absoluteString))
    }

    func testVisibleLoadPriorityOvertakesQueuedPrefetch() async {
        let png = self.png
        let stub = FetchStub { url, _ in
            if url.absoluteString.contains("blocker") {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, networkLimit: 1)
        let blocker = request("blocker.png")
        let low = request("low.png")
        let visible = request("visible.png")

        let blockerTask = Task { await pipeline.warm(blocker) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let lowTask = Task { await pipeline.warm(low) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let visibleTask = Task { await pipeline.load(visible) }

        _ = await visibleTask.value
        await lowTask.value
        await blockerTask.value

        let calls = await stub.calls.map(\.url)
        XCTAssertEqual(calls, [
            blocker.url.absoluteString,
            visible.url.absoluteString,
            low.url.absoluteString,
        ], "visible priority must pass an already queued byte prefetch")
    }

    func testByteWarmPrefetchYieldsToDecodePrefetch() async {
        let png = self.png
        let stub = FetchStub { url, _ in
            if url.absoluteString.contains("blocker") {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, networkLimit: 1)
        let blocker = request("blocker.png")
        let warm = request("warm.png")
        let decode = request("decode.png")

        let blockerTask = Task { await pipeline.warm(blocker) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        pipeline.prefetch([warm], namespace: "reader-warm", decode: false)
        try? await Task.sleep(nanoseconds: 20_000_000)
        pipeline.prefetch([decode], namespace: "reader-decode", decode: true)

        let startedAll = await waitUntil { await stub.count >= 3 }
        await blockerTask.value
        XCTAssertTrue(startedAll)
        let calls = await stub.calls.map(\.url)
        XCTAssertEqual(calls, [
            blocker.url.absoluteString,
            decode.url.absoluteString,
            warm.url.absoluteString,
        ], "compressed-byte corridor warmup must not overtake page decode prefetch")
    }

    func testDiskHitRevalidatesWithETagAndNotModifiedKeepsBytes() async throws {
        let png = self.png
        let stub = FetchStub { _, validator in
            validator == nil ? .data(png, etag: "E1") : .notModified
        }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, revalidateAfter: 0)
        let req = request("a/1.png")
        let initialImage = await pipeline.load(req)
        XCTAssertNotNil(initialImage)

        pipeline.clearMemoryAndInFlight()
        let diskImage = await pipeline.load(req)
        XCTAssertNotNil(diskImage)
        let revalidated = await waitUntil { await stub.count >= 2 }
        XCTAssertTrue(revalidated)

        let calls = await stub.calls
        let firstCall = try XCTUnwrap(calls.first)
        let secondCall = try XCTUnwrap(calls.dropFirst().first)
        XCTAssertNil(firstCall.validator)
        XCTAssertEqual(secondCall.validator, "E1")
    }

    /// A disk hit paints from stale bytes while revalidation runs in the
    /// background. If the 304 completes before the decode stores the memory
    /// entry, the new validation time must still win over the old payload's
    /// fetchedAt (otherwise the next display triggers another conditional GET).
    func testDiskHitRevalidationLeavesFreshValidationTimeInMemory() async throws {
        let png = self.png
        let stub = FetchStub { _, validator in
            validator == nil ? .data(png, etag: "E1") : .notModified
        }
        let root = tempRoot()
        let first = makePipeline(root: root, stub: stub, revalidateAfter: 1.0)
        let req = request("a/1.png")
        let initial = await first.load(req)
        XCTAssertNotNil(initial)

        let restarted = makePipeline(root: root, stub: stub, revalidateAfter: 1.0)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        let diskImage = await restarted.load(req)
        XCTAssertNotNil(diskImage)
        let revalidated = await waitUntil { await stub.count >= 2 }
        XCTAssertTrue(revalidated)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(restarted.cachedImageNeedsRevalidation(for: req))
    }

    /// A disk decode blocked past the 304 completion must still inherit the
    /// fresh validation time (no second conditional request on next display).
    func testDiskDecodeFinishingAfter304KeepsValidationTime() async throws {
        let png = self.png
        let stub = FetchStub { _, validator in
            validator == nil ? .data(png, etag: "E1") : .notModified
        }
        let root = tempRoot()
        let seeded = makePipeline(root: root, stub: stub, revalidateAfter: 0.05)
        let req = request("race.png")
        let first = await seeded.load(req)
        XCTAssertNotNil(first)
        try? await Task.sleep(nanoseconds: 80_000_000)

        let restarted = makePipeline(root: root, stub: stub, revalidateAfter: 0.05)
        let decodeGate = PipelineTestGate()
        restarted.setDecodeStartHookForTesting { request in
            if request.url == req.url { await decodeGate.enterAndWait() }
        }
        defer { restarted.setDecodeStartHookForTesting(nil) }
        let loadTask = Task { await restarted.load(req) }
        let decodeStarted = await waitUntil { await decodeGate.enteredCount >= 1 }
        XCTAssertTrue(decodeStarted)
        let revalidated = await waitUntil {
            await stub.calls.contains { $0.validator == "E1" }
                && restarted.revalidationTaskCountForTesting() == 0
        }
        XCTAssertTrue(revalidated)
        await decodeGate.release()

        let image = await loadTask.value
        XCTAssertNotNil(image)
        XCTAssertFalse(restarted.cachedImageNeedsRevalidation(for: req),
                       "decode completed after 304 must retain the fresh validation time")
    }

    func testChangedRevalidationInvalidatesMemoryForURL() async throws {
        let png = self.png
        let stub = FetchStub { _, validator in
            // Even identical bytes count as a changed representation when the
            // server supplies a new validator — the memory entry must die.
            validator == nil ? .data(png, etag: "E1") : .data(png, etag: "E2")
        }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, revalidateAfter: 0)
        let req = request("a/1.png")
        let initialImage = await pipeline.load(req)
        XCTAssertNotNil(initialImage)

        pipeline.clearMemoryAndInFlight()
        let diskImage = await pipeline.load(req)
        XCTAssertNotNil(diskImage)
        let invalidated = await waitUntil {
            await stub.count >= 2 && pipeline.cachedImage(for: req) == nil
        }

        XCTAssertTrue(invalidated,
                      "changed bytes must invalidate all prepared renditions for the URL")
        let calls = await stub.calls
        let secondCall = try XCTUnwrap(calls.dropFirst().first)
        XCTAssertEqual(secondCall.validator, "E1")
    }

    /// Regression for the restart leak: clear, refill the cache, recreate a
    /// pipeline at the same root (the app-restart equivalent), then clear
    /// once more. The pre-restart bytes must not become visible again.
    func testUserDiskClearDoesNotResurrectBytesAcrossPipelineRestart() async {
        let png = self.png
        let root = tempRoot()
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let first = makePipeline(root: root, stub: stub)
        let req = request("a/1.png")

        let initial = await first.load(req)
        XCTAssertNotNil(initial)
        await first.clearMemoryInFlightAndScopedDiskAndWait()
        let refilled = await first.load(req)
        XCTAssertNotNil(refilled)
        let beforeRestart = await stub.count
        XCTAssertEqual(beforeRestart, 2)

        let restarted = makePipeline(root: root, stub: stub)
        await restarted.clearMemoryInFlightAndScopedDiskAndWait()
        let reloaded = await restarted.load(req)
        XCTAssertNotNil(reloaded)

        let count = await stub.count
        XCTAssertEqual(count, 3,
                       "the second clear must empty the active cache instead of resurrecting the pre-restart namespace")
    }

    func testCoverAndFastDecodeDownsampleWhileFullKeepsSourceSize() async {
        let large = pngData(width: 2400, height: 1600)
        let stub = FetchStub { _, _ in .data(large, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let cover = ImageRequest(
            url: URL(string: "https://example.test/thumb/cover.png?w=400")!,
            purpose: .cover, variantWidth: 400)
        let fast = request("p.png", purpose: .pageFast, variantWidth: 300)
        let full = request("p.png", purpose: .pageFull)

        let coverImage = await pipeline.load(cover)
        let fastImage = await pipeline.load(fast)
        let fullImage = await pipeline.load(full)

        XCTAssertNotNil(coverImage)
        let coverPixels = coverImage!.size.width * coverImage!.scale
            * coverImage!.size.height * coverImage!.scale
        XCTAssertLessThanOrEqual(coverPixels, 1024 * 1024 * 1.02)
        XCTAssertNotNil(fastImage)
        let fastWidth = fastImage!.size.width * fastImage!.scale
        XCTAssertLessThanOrEqual(fastWidth, 300.5)
        XCTAssertEqual(fastImage!.size.height * fastImage!.scale, 200, accuracy: 1)
        XCTAssertNotNil(fullImage)
        XCTAssertEqual(fullImage!.size.width * fullImage!.scale, 2400, accuracy: 1.5)
    }

    /// Existing scopes can each grow under their 1GB cap while the total
    /// exceeds the global cap; periodic writes must catch that without a new
    /// scope ever being created.
    func testPeriodicGlobalTrimEvictsOldestScopeAcrossWrites() async throws {
        let png = self.png
        let bytes = Int64(png.count)
        let root = tempRoot()
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = ImagePipeline(
            diskRoot: root,
            networkLimit: 1,
            diskCapacityBytes: bytes * 10,
            globalDiskCapacityBytes: bytes + bytes / 2,
            globalTrimWriteInterval: 1)
        let fetcher: ImagePipeline.Fetcher = { url, validator in
            try await stub.fetch(url, validator: validator)
        }
        pipeline.configure(scope: "scope-a", fetcher: fetcher, offlineResolver: nil)
        let reqA = request("a.png")
        let firstA = await pipeline.load(reqA)
        XCTAssertNotNil(firstA)
        await pipeline.waitForGlobalTrimForTesting()
        try? await Task.sleep(nanoseconds: 20_000_000)

        pipeline.configure(scope: "scope-b", fetcher: fetcher, offlineResolver: nil)
        await pipeline.waitForGlobalTrimForTesting()
        let reqB = request("b.png")
        let firstB = await pipeline.load(reqB)
        XCTAssertNotNil(firstB)
        await pipeline.waitForGlobalTrimForTesting()

        // Total 2N exceeded the 1.5N global cap (scope-b active, scope-a
        // inactive); A is the oldest payload. Switch back to scope-a so a
        // surviving disk entry would be a cache hit there; only an evicted
        // entry causes the second network fetch asserted below.
        pipeline.clearMemoryAndInFlight()
        pipeline.configure(scope: "scope-a", fetcher: fetcher, offlineResolver: nil)
        _ = await pipeline.load(reqA)
        let calls = await stub.calls.map(\.url)
        XCTAssertEqual(calls.filter { $0 == reqA.url.absoluteString }.count, 2,
                       "oldest scope payload should be evicted by periodic global trim")
        XCTAssertEqual(calls.filter { $0 == reqB.url.absoluteString }.count, 1)
    }

    func testLegacyApplicationSupportDiskCacheIsRemovedOnCleanup() throws {
        let support = tempRoot()
        let legacy = support.appendingPathComponent("BookqImageCache", isDirectory: true)
        try FileManager.default.createDirectory(
            at: legacy.appendingPathComponent("scope"), withIntermediateDirectories: true)
        try Data([1]).write(to: legacy.appendingPathComponent("scope/a.img"))
        let sibling = support.appendingPathComponent("keep.txt")
        try Data([2]).write(to: sibling)

        ImagePipeline.removeLegacyDiskCache(in: support)

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
    }

    /// Prefetch/warm paths must not create URL priority tokens before a task
    /// exists: memory hits and offline file hits leave no tasks to prune them.
    func testPrefetchAndWarmHitsDoNotLeavePriorityTokens() async throws {
        let png = self.png
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let cached = request("cached.png")
        _ = await pipeline.load(cached)
        XCTAssertEqual(pipeline.priorityTokenCountForTesting(), 0)

        pipeline.prefetch([cached], namespace: "decode", decode: true)
        await pipeline.waitForPrefetchForTesting(namespace: "decode")
        XCTAssertEqual(pipeline.priorityTokenCountForTesting(), 0,
                       "memory-hit decode prefetch must not leave a URL token")

        let offlineRoot = tempRoot()
        try FileManager.default.createDirectory(at: offlineRoot, withIntermediateDirectories: true)
        let offlineFile = offlineRoot.appendingPathComponent("page.png")
        try png.write(to: offlineFile)
        let offlinePipeline = makePipeline(
            root: tempRoot(), stub: stub,
            offlineResolver: { _ in offlineFile })
        let offlineRequest = request("offline.png")
        await offlinePipeline.warm(offlineRequest)
        XCTAssertEqual(offlinePipeline.priorityTokenCountForTesting(), 0,
                       "offline-hit byte warm must not leave a URL token")
    }

    /// A portrait fast rendition must be bounded by width, not by its longer
    /// edge: a 600x1200 source requested at w=300 stays 300x600 (a long-edge
    /// cap would collapse it to 150x300).
    func testPortraitFastRenditionIsBoundedByWidthNotLongEdge() async {
        let portrait = pngData(width: 600, height: 1200)
        let stub = FetchStub { _, _ in .data(portrait, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let fast = request("portrait.png", purpose: .pageFast, variantWidth: 300)

        let image = await pipeline.load(fast)

        XCTAssertNotNil(image)
        let width = image!.size.width * image!.scale
        let height = image!.size.height * image!.scale
        XCTAssertEqual(width, 300, accuracy: 1.5)
        XCTAssertEqual(height, 600, accuracy: 1.5)
    }

    func testHugeOriginalPageIsBoundedByPixelBudget() async {
        // 3000x6000 is an 18MP portrait scan. A 10MP pixel budget yields
        // ~2236x4472: the longer edge exceeds the old 4096 long-edge cap and
        // leaves room for the fast corridor alongside full pages in the cache.
        let huge = pngData(width: 3000, height: 6000)
        let budget = Double(ImagePipeline.maxDecodedPagePixels)
        let stub = FetchStub { _, _ in .data(huge, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let full = request("huge.png", purpose: .pageFull)

        let image = await pipeline.load(full)

        XCTAssertNotNil(image)
        let width = image!.size.width * image!.scale
        let height = image!.size.height * image!.scale
        XCTAssertLessThanOrEqual(width * height, budget * 1.02)
        XCTAssertGreaterThan(max(width, height), 4096.5,
                             "pixel budget must not squeeze to a 4096 long edge")
        XCTAssertEqual(width / height, 0.5, accuracy: 0.01)
    }

    func testTallPortraitPageKeepsWidthUnderPixelBudget() async {
        let tall = pngData(width: 1000, height: 9000)
        let stub = FetchStub { _, _ in .data(tall, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let full = request("tall.png", purpose: .pageFull)

        let image = await pipeline.load(full)

        XCTAssertNotNil(image)
        let width = image!.size.width * image!.scale
        let height = image!.size.height * image!.scale
        XCTAssertEqual(width, 1000, accuracy: 1.5)
        XCTAssertGreaterThan(height, 8900,
                             "9MP portrait scan is within budget and must not be squeezed")
    }

    func testCorruptOfflineBytesFallBackToNetwork() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let broken = root.appendingPathComponent("broken-page.bin")
        try Data([0, 1, 2, 3]).write(to: broken)
        let png = self.png
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, offlineResolver: { _ in broken })
        let req = request("a/page.png")

        let image = await pipeline.load(req)

        XCTAssertNotNil(image, "corrupt offline bytes must not permanently block the page")
        let count = await stub.count
        XCTAssertEqual(count, 1, "network fallback fetches exactly once")
    }

    func testVisibleJoinDoesNotRestartInFlightPrefetch() async {
        let png = self.png
        let stub = FetchStub { _, _ in
            try? await Task.sleep(nanoseconds: 150_000_000)
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(root: tempRoot(), stub: stub, networkLimit: 1)
        let target = request("target.png")

        pipeline.prefetch([target], namespace: "reader-warm", decode: false)
        let started = await waitUntil { await stub.count >= 1 }
        XCTAssertTrue(started)
        let image = await pipeline.load(target)
        XCTAssertNotNil(image)
        let count = await stub.count
        XCTAssertEqual(count, 1, "coalescing visible load must join, not restart, the in-flight fetch")
    }

    func testVisibleLoadRaisesPriorityOfExistingPrefetchTask() async {
        let png = self.png
        let blockerGate = PipelineTestGate()
        let stub = FetchStub { url, _ in
            if url.absoluteString.contains("blocker") {
                await blockerGate.enterAndWait()
            }
            return .data(png, etag: nil)
        }
        let pipeline = makePipeline(
            root: tempRoot(), stub: stub, networkLimit: 1)
        let blocker = request("blocker.png")
        let target = request("target.png")
        let competitor = request("competitor.png")

        let blockerTask = Task { await pipeline.warm(blocker) }
        let blockerStarted = await waitUntil {
            await stub.calls.contains { $0.url == blocker.url.absoluteString }
        }
        XCTAssertTrue(blockerStarted)
        // Byte prefetch is priority 3 and queues first; the competitor warm
        // is priority 1 and would run ahead of it without the visible join.
        pipeline.prefetch([target], namespace: "reader-warm", decode: false)
        let targetQueued = await waitUntil {
            await pipeline.networkWaitingCountForTesting() >= 1
        }
        XCTAssertTrue(targetQueued)
        let competitorTask = Task { await pipeline.warm(competitor) }
        let competitorQueued = await waitUntil {
            await pipeline.networkWaitingCountForTesting() >= 2
        }
        XCTAssertTrue(competitorQueued)
        let visibleTask = Task { await pipeline.load(target) }
        let raised = await waitUntil {
            pipeline.priorityOfQueuedDataTaskForTesting(
                urlKey: target.url.absoluteString) == 0
        }
        XCTAssertTrue(raised, "visible join must raise the queued prefetch token")
        await blockerGate.release()

        let image = await visibleTask.value
        await blockerTask.value
        await competitorTask.value

        XCTAssertNotNil(image)
        let calls = await stub.calls.map(\.url)
        let targetIndex = calls.firstIndex(of: target.url.absoluteString)
        let competitorIndex = calls.firstIndex(of: competitor.url.absoluteString)
        XCTAssertNotNil(targetIndex)
        XCTAssertNotNil(competitorIndex)
        XCTAssertTrue(targetIndex! < competitorIndex!,
                      "visible join must raise the queued prefetch's priority past warm: \(calls)")
    }

    /// A decode that already began must finish and publish to memory even if
    /// its prefetch plan is replaced while it runs; cancelling it would throw
    /// away the bitmap and require a second decode.
    func testPrefetchReplacementKeepsStartedDecodeResult() async {
        let png = pngData(width: 600, height: 800)
        let stub = FetchStub { _, _ in .data(png, etag: nil) }
        let pipeline = makePipeline(root: tempRoot(), stub: stub)
        let decodeGate = PipelineTestGate()
        pipeline.setDecodeStartHookForTesting { request in
            if request.url.absoluteString.contains("target.png") {
                await decodeGate.enterAndWait()
            }
        }
        defer { pipeline.setDecodeStartHookForTesting(nil) }
        let target = request("target.png", purpose: .pageFull)
        let other = request("other.png", purpose: .pageFull)

        pipeline.prefetch([target], namespace: "reader", decode: true)
        let targetDecodeStarted = await waitUntil {
            await decodeGate.enteredCount >= 1
        }
        XCTAssertTrue(targetDecodeStarted)
        pipeline.prefetch([other], namespace: "reader", decode: true)
        await decodeGate.release()

        let targetStored = await waitUntil {
            pipeline.cachedImage(for: target) != nil
        }
        XCTAssertTrue(targetStored,
                      "started decode must finish and populate memory after replacement")
        let otherStored = await waitUntil {
            pipeline.cachedImage(for: other) != nil
        }
        XCTAssertTrue(otherStored)
    }

}

/// One-shot async gate with an entry observation point for tests.
private actor PipelineTestGate {
    private(set) var enteredCount = 0
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var released = false

    func enterAndWait() async {
        enteredCount += 1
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
