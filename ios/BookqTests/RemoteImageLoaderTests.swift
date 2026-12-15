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
        for _ in 0..<40 where loader.image(for: url, maxPixelSize: 128) == nil {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNotNil(loader.image(for: url, maxPixelSize: 128))
        let visible = await loader.load(url, maxPixelSize: 128)
        XCTAssertNotNil(visible)
        XCTAssertEqual(calls, 1)
    }
}
