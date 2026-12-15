import XCTest
@testable import Bookq

/// RemoteImageLoader compatibility facade tests — cache-epoch behavior is
/// preserved while the implementation delegates to the media pipeline.
@MainActor
final class RemoteImageLoaderTests: XCTestCase {
    /// 32x32 opaque PNG — large enough for UIKit display preparation.
    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAOUlEQVR4nO3RQQ0AQAjEwOXU4D8IPAnlw68jYElKTXcuvdP1eGDBHyATIRMhEyETIRMhEyETIROFfN/nAUTFOdz1AAAAAElFTkSuQmCC")!

    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    /// In-flight fetch completing after clear() returns nil and does not
    /// re-cache the stale image; the next load refetches.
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
        let counter = Counter()
        loader.fetcher = { _ in
            await counter.increment()
            return png
        }
        let url = URL(string: "https://x.example/image/a/1.jpg")!
        let first = await loader.load(url)
        let second = await loader.load(url)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)                  // prepared memory hit
        XCTAssertNotNil(loader.image(for: url),
                        "synchronous cache lookup must be populated after load")
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
    }

    func testPurposeInferenceSeparatesCoversPagesAndWidthVariants() {
        let thumb = RemoteImageLoader.request(for: URL(
            string: "https://x.example/thumb/a/cover.jpg?w=400")!)
        XCTAssertEqual(thumb.purpose, .cover)
        XCTAssertEqual(thumb.variantWidth, 400)

        let sprite = RemoteImageLoader.request(for: URL(
            string: "https://x.example/api/v1/thumb-sprite?folder=a&w=400")!)
        XCTAssertEqual(sprite.purpose, .cover)

        let view = RemoteImageLoader.request(for: URL(
            string: "https://x.example/view/a/1.jpg?w=1600")!)
        XCTAssertEqual(view.purpose, .pageFull)
        XCTAssertEqual(view.variantWidth, 1600)

        let original = RemoteImageLoader.request(for: URL(
            string: "https://x.example/image/a/1.jpg")!)
        XCTAssertEqual(original.purpose, .pageFull)
        XCTAssertNil(original.variantWidth)
    }

    func testOfflineResolverBeatsNetwork() async throws {
        let png = self.png
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let local = dir.appendingPathComponent("page.png")
        try png.write(to: local)
        let loader = RemoteImageLoader()
        let counter = Counter()
        loader.fetcher = { _ in
            await counter.increment()
            return png
        }
        loader.offlineResolver = { _ in local }
        let url = URL(string: "https://x.example/image/a/1.jpg")!

        let img = await loader.load(url)

        XCTAssertNotNil(img)
        let calls = await counter.value
        XCTAssertEqual(calls, 0)
    }
}
