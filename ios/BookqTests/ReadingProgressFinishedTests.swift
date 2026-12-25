import XCTest
@testable import Bookq

/// Review DC_kwDOU81-HM4BOHJA / DC_kwDOU81-HM4BOHLn: the continue shelf
/// judged "finished" as `page + 2 >= total` while the series header used
/// `page + 1`. Both now go through `Entry.isFinished`, which counts the
/// final spread via the locally recorded `lastVisible`.
@MainActor
final class ReadingProgressFinishedTests: XCTestCase {
    nonisolated private static let scope = "progress-finished.test|anon"
    private typealias Entry = ReadingProgressStore.Entry

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "bookq_progress_v1:\(Self.scope)")
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "bookq_progress_v1:\(Self.scope)")
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
    }

    private func entry(_ page: Int, of total: Int, ts: Int, last: Int? = nil) -> Entry {
        Entry(page: page, total: total, ts: ts, title: nil, lastVisible: last)
    }

    private func shelf(_ entries: [(String, Entry)], limit: Int = ContinueShelf.maxCards)
        -> [String] {
        ContinueShelf.select(entries.map { (path: $0.0, entry: $0.1) },
                             include: { _ in true },
                             workKey: { path in
                                 path.split(separator: "/").first.map(String.init) ?? path
                             },
                             limit: limit)
            .map(\.path)
    }

    // MARK: - Continue shelf

    func testFinishedVolumeFoldsIntoNewerCardOfTheSameWork() {
        let out = shelf([
            ("Series/vol2", entry(3, of: 10, ts: 2)),
            ("Series/vol1", entry(9, of: 10, ts: 1)),
        ])
        XCTAssertEqual(out, ["Series/vol2"])
    }

    /// The review's case: 3 pages, stopped on page 2 in single-page mode.
    func testOnePageLeftKeepsItsOwnCard() {
        let out = shelf([
            ("Series/vol2", entry(0, of: 10, ts: 2)),
            ("Series/vol1", entry(1, of: 3, ts: 1, last: 1)),
        ])
        XCTAssertEqual(out, ["Series/vol2", "Series/vol1"])
    }

    func testFinalSpreadCountsAsFinishedThroughLastVisible() {
        let out = shelf([
            ("Series/vol2", entry(0, of: 10, ts: 2)),
            ("Series/vol1", entry(8, of: 10, ts: 1, last: 9)),
        ])
        XCTAssertEqual(out, ["Series/vol2"])
    }

    /// A position from the server slot has no `lastVisible`: judged on the
    /// saved page alone, so it is never folded away with a page left.
    func testRemoteEntryWithoutLastVisibleIsJudgedStrictly() {
        let out = shelf([
            ("Series/vol2", entry(0, of: 10, ts: 2)),
            ("Series/vol1", entry(8, of: 10, ts: 1)),
        ])
        XCTAssertEqual(out, ["Series/vol2", "Series/vol1"])
    }

    func testDifferentWorksAndEmptyEntriesAndLimit() {
        let out = shelf([
            ("A", entry(9, of: 10, ts: 4)),
            ("B", entry(9, of: 10, ts: 3)),
            ("Empty", entry(0, of: 0, ts: 2)),
            ("C", entry(0, of: 10, ts: 1)),
        ], limit: 2)
        XCTAssertEqual(out, ["A", "B"], "finished works of their own keep a card")
    }

    // MARK: - Store

    func testRecordKeepsLastVisibleLocallyAndPersistsIt() {
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        store.record(path: "W", page: 8, total: 10, lastVisible: 9)
        XCTAssertEqual(store.entries["W"]?.lastVisible, 9)
        XCTAssertTrue(store.entries["W"]?.isFinished ?? false)
        let reloaded = ReadingProgressStore(scopeProvider: { Self.scope })
        XCTAssertEqual(reloaded.entries["W"]?.lastVisible, 9)
    }

    /// A same-page re-save may widen the spread (mode switch) — the label
    /// updates, the ts does not (no clobbering another device's newer slot).
    func testSamePositionUpdatesLastVisibleWithoutNewTimestamp() throws {
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        store.record(path: "W", page: 8, total: 10, lastVisible: 8)
        let ts = try XCTUnwrap(store.entries["W"]?.ts)
        store.record(path: "W", page: 8, total: 10, lastVisible: 9)
        XCTAssertEqual(store.entries["W"]?.lastVisible, 9)
        XCTAssertEqual(store.entries["W"]?.ts, ts)
    }

    /// Read to the end in a spread, then rotated to single-page (or reopened
    /// in portrait): the screen narrows, the book stays finished.
    func testSamePositionNeverNarrowsLastVisible() {
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        store.record(path: "W", page: 8, total: 10, lastVisible: 9)
        store.record(path: "W", page: 8, total: 10, lastVisible: 8)
        XCTAssertEqual(store.entries["W"]?.lastVisible, 9)
        XCTAssertTrue(store.entries["W"]?.isFinished ?? false)
    }

    /// Entries saved by earlier versions have no `lastVisible` key.
    func testLegacyEntriesWithoutLastVisibleStillDecode() throws {
        let json = #"{"W":{"page":2,"total":3,"ts":5,"title":"W"}}"#
        UserDefaults.standard.set(Data(json.utf8), forKey: "bookq_progress_v1:\(Self.scope)")
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        let e = try XCTUnwrap(store.entries["W"])
        XCTAssertNil(e.lastVisible)
        XCTAssertTrue(e.isFinished)
        XCTAssertEqual(e.fraction, 1)
    }

    func testRemoteMergeKeepsLastVisibleOnlyForTheSamePage() {
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        store.record(path: "W", page: 8, total: 10, lastVisible: 9)
        store.mergeRemote(path: "W", page: 8, total: 10, ts: Int.max / 2)
        XCTAssertEqual(store.entries["W"]?.lastVisible, 9)
        store.mergeRemote(path: "W", page: 3, total: 10, ts: Int.max / 2 + 1)
        XCTAssertNil(store.entries["W"]?.lastVisible)
    }
}
