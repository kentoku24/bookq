import XCTest
@testable import Bookq

@MainActor
final class BrowseLevelCacheTests: XCTestCase {
    private func key(path: String = "", query: String = "") -> BrowseLevelCacheKey {
        BrowseLevelCacheKey(
            path: path, query: query, layoutRaw: "tile", apiBaseURL: nil,
            libraryRevision: 1, progressRevision: 1, offlineRevision: 1,
            visibilityHidden: [], visibilityShowAll: false,
            visibilityTopLevelRevision: 0)
    }

    func testReusesItemsForEqualKeyAndRebuildsOnChange() {
        let cache = BrowseLevelCache()
        var builds = 0
        let first = cache.items(for: key()) {
            builds += 1
            return []
        }
        let second = cache.items(for: key()) {
            builds += 1
            return []
        }
        XCTAssertEqual(first, second)
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(cache.buildCount, 1)

        _ = cache.items(for: key(query: "vol")) {
            builds += 1
            return []
        }
        XCTAssertEqual(builds, 2)
        XCTAssertEqual(cache.buildCount, 2)
    }
}
