import XCTest
@testable import BookqCore

/// Pure rules of the UICollectionView browse grid: geometry, cover
/// prefetch range, snapshot diff and the id-based scroll memory.
final class BrowseGridTests: XCTestCase {

    // MARK: Geometry

    /// Every width from a phone to a wide iPad, at 2× and 3×: the cells
    /// plus gaps always fit (no wrapped column), the width sits on the
    /// pixel grid, and the column count is the adaptive fit's.
    func testGeometryNeverWrapsAndSnapsToPixels() {
        for scale in [2.0, 3.0] as [CGFloat] {
            for minimum in [104.0, 160.0] as [CGFloat] {
                var w: CGFloat = 300
                while w <= 1400 {
                    let g = BrowseGridGeometry(availableWidth: w, tile: true, minimum: minimum,
                                               spacing: 12, scale: scale)
                    XCTAssertEqual(g.columns, BrowseModel.gridColumns(
                        isTileLayout: true, minimum: minimum, availableWidth: w, spacing: 12))
                    XCTAssertLessThanOrEqual(g.rowWidth, w + 0.0001, "w=\(w) scale=\(scale)")
                    let px = g.cellWidth * scale
                    XCTAssertEqual(px, px.rounded(), accuracy: 0.0001, "w=\(w) scale=\(scale)")
                    // Flooring loses less than one pixel per column.
                    XCTAssertGreaterThan(g.rowWidth + CGFloat(g.columns) / scale, w - 0.0001)
                    w += 1.0 / 3.0
                }
            }
        }
    }

    func testGeometryRowLayoutIsOneFullColumn() {
        let g = BrowseGridGeometry(availableWidth: 358, tile: false, minimum: 104,
                                   spacing: 12, scale: 3)
        XCTAssertEqual(g.columns, 1)
        XCTAssertEqual(g.cellWidth, 358)
    }

    func testGeometryDegenerateInputs() {
        let zero = BrowseGridGeometry(availableWidth: 0, tile: true, minimum: 104,
                                      spacing: 12, scale: 3)
        XCTAssertEqual(zero.columns, 1)
        XCTAssertEqual(zero.cellWidth, 1)
        let nan = BrowseGridGeometry(availableWidth: .nan, tile: true, minimum: 104,
                                     spacing: 12, scale: 0)
        XCTAssertEqual(nan.columns, 1)
        XCTAssertEqual(nan.cellWidth, 1)
    }

    // MARK: Prefetch plan

    func testPrefetchCompletesRowThenRowsAheadThenBehind() {
        // 3 columns, items 6...11 visible (rows 2–3), scrolling down.
        let plan = BrowsePrefetchPlan.indices(visible: 6...11, count: 40, columns: 3,
                                              rowsAhead: 2, rowsBehind: 1)
        XCTAssertEqual(plan, [12, 13, 14, 15, 16, 17, 5, 4, 3])
    }

    func testPrefetchPartialLastRowIsCompletedFirst() {
        let plan = BrowsePrefetchPlan.indices(visible: 3...7, count: 40, columns: 3,
                                              rowsAhead: 1, rowsBehind: 0)
        // 8 finishes row 2, then row 3 (9...11).
        XCTAssertEqual(plan, [8, 9, 10, 11])
    }

    func testPrefetchScrollingUpLeadsWithRowsAbove() {
        let plan = BrowsePrefetchPlan.indices(visible: 9...14, count: 40, columns: 3,
                                              rowsAhead: 2, rowsBehind: 1, scrollingDown: false)
        XCTAssertEqual(plan, [8, 7, 6, 5, 4, 3, 15, 16, 17])
    }

    func testPrefetchClampsToBounds() {
        XCTAssertEqual(BrowsePrefetchPlan.indices(visible: 0...4, count: 6, columns: 3,
                                                  rowsAhead: 3, rowsBehind: 3), [5])
        XCTAssertEqual(BrowsePrefetchPlan.indices(visible: 0...2, count: 0, columns: 3), [])
        // A stale visible range past the end is clamped to the last item
        // (row 1 = items 2, 3): the rest of that row, then one row above —
        // never an index that does not exist.
        XCTAssertEqual(BrowsePrefetchPlan.indices(visible: 10...20, count: 4, columns: 2,
                                                  rowsAhead: 1, rowsBehind: 1), [2, 1, 0])
    }

    func testPrefetchNeverIncludesVisibleItems() {
        let visible = 12...26
        let plan = BrowsePrefetchPlan.indices(visible: visible, count: 100, columns: 4,
                                              rowsAhead: 3, rowsBehind: 2)
        XCTAssertTrue(plan.allSatisfy { !visible.contains($0) })
        XCTAssertEqual(Set(plan).count, plan.count, "no duplicates")
    }

    // MARK: Diff plan

    func testDiffSameIdsOnlyReconfiguresChangedSignatures() {
        let plan = BrowseDiffPlan.make(
            old: [("a", 1), ("b", 2), ("c", 3)],
            new: [("a", 1), ("b", 20), ("c", 3)])
        XCTAssertFalse(plan.idsChanged)
        XCTAssertEqual(plan.ids, ["a", "b", "c"])
        XCTAssertEqual(plan.changed, ["b"])
    }

    func testDiffInsertionChangesIdsButKeepsSurvivors() {
        let plan = BrowseDiffPlan.make(
            old: [("a", 1), ("c", 3)],
            new: [("a", 1), ("b", 2), ("c", 30)])
        XCTAssertTrue(plan.idsChanged)
        XCTAssertEqual(plan.ids, ["a", "b", "c"])
        // A brand-new item is not "changed"; a survivor with new content is.
        XCTAssertEqual(plan.changed, ["c"])
    }

    func testDiffReorderIsAnIdChange() {
        let plan = BrowseDiffPlan.make(old: [("a", 1), ("b", 2)], new: [("b", 2), ("a", 1)])
        XCTAssertTrue(plan.idsChanged)
        XCTAssertEqual(plan.changed, [])
    }

    func testDiffDropsDuplicateIds() {
        let plan = BrowseDiffPlan.make(old: [(String, Int)](),
                                       new: [("a", 1), ("b", 2), ("a", 3)])
        XCTAssertEqual(plan.ids, ["a", "b"])
        XCTAssertTrue(plan.idsChanged)
    }

    // MARK: Scroll anchor

    func testAnchorCaptureSkipsItemsAboveViewportAndKeepsRowOrder() {
        let items: [(id: String, minY: CGFloat, maxY: CGFloat)] = [
            ("r0c0", 0, 180), ("r0c1", 0, 180),          // fully above
            ("r1c1", 198, 378), ("r1c0", 198, 378),      // partly above
            ("r2c0", 396, 576),
        ]
        let anchor = BrowseScrollAnchor.capture(items: items, viewportTop: 250)
        XCTAssertEqual(anchor?.entries.map(\.id), ["r1c1", "r1c0", "r2c0"])
        XCTAssertEqual(anchor?.entries.first?.top, -52)
    }

    func testAnchorCaptureEmptyIsNil() {
        XCTAssertNil(BrowseScrollAnchor.capture(items: [], viewportTop: 0))
        XCTAssertNil(BrowseScrollAnchor.capture(items: [("a", 0, 10)], viewportTop: 10))
    }

    func testAnchorRestoresByIdAfterItemsMove() {
        let anchor = BrowseScrollAnchor(entries: [.init(id: "x", top: -40),
                                                  .init(id: "y", top: 140)])
        // A new item above pushed "x" down by one 198 pt row.
        let frames: [String: CGFloat] = ["x": 594, "y": 774]
        XCTAssertEqual(anchor.restoredViewportTop(minY: { frames[$0] }, range: 0...5000), 634)
    }

    func testAnchorFallsBackToNextSurvivingEntry() {
        let anchor = BrowseScrollAnchor(entries: [.init(id: "gone", top: 0),
                                                  .init(id: "y", top: 100)])
        XCTAssertEqual(anchor.restoredViewportTop(minY: { $0 == "y" ? 500 : nil },
                                                  range: 0...5000), 400)
        XCTAssertNil(anchor.restoredViewportTop(minY: { _ in nil }, range: 0...5000))
    }

    func testAnchorRestoreIsClampedToScrollableRange() {
        let anchor = BrowseScrollAnchor(entries: [.init(id: "a", top: 300)])
        XCTAssertEqual(anchor.restoredViewportTop(minY: { _ in 100 }, range: 0...900), 0)
        XCTAssertEqual(anchor.restoredViewportTop(minY: { _ in 2000 }, range: -20...900), 900)
    }

    // MARK: Scroll memory

    func testMemoryRoundTripsPerLevel() {
        var memory = BrowseScrollMemory()
        let a = BrowseScrollAnchor(entries: [.init(id: "a", top: 0)])
        memory.save(a, level: "", scope: "h|u")
        XCTAssertEqual(memory.anchor(level: "", scope: "h|u"), a)
        XCTAssertNil(memory.anchor(level: "Series", scope: "h|u"))
        memory.save(nil, level: "", scope: "h|u")
        XCTAssertNil(memory.anchor(level: "", scope: "h|u"))
    }

    func testMemoryForgetsEverythingOnScopeChange() {
        var memory = BrowseScrollMemory()
        let a = BrowseScrollAnchor(entries: [.init(id: "a", top: 0)])
        memory.save(a, level: "", scope: "host|alice")
        // Another account on the same server reads nothing …
        XCTAssertNil(memory.anchor(level: "", scope: "host|bob"))
        // … and switching back does not resurrect alice's position.
        XCTAssertNil(memory.anchor(level: "", scope: "host|alice"))
        XCTAssertTrue(memory.isEmpty)
    }

    func testMemoryClear() {
        var memory = BrowseScrollMemory()
        memory.save(BrowseScrollAnchor(entries: [.init(id: "a", top: 0)]),
                    level: "", scope: "h|u")
        memory.clear()
        XCTAssertNil(memory.scope)
        XCTAssertNil(memory.anchor(level: "", scope: "h|u"))
    }
}
