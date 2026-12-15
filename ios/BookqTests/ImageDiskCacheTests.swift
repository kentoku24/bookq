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
}
