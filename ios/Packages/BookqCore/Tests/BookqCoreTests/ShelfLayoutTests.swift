import XCTest
@testable import BookqCore

final class ShelfLayoutTests: XCTestCase {
    private func books(_ n: Int, prefix: String = "b", volumes: Int = 0) -> [ShelfBook] {
        (0..<n).map { ShelfBook(id: "\(prefix)\($0)", volumes: volumes) }
    }

    func testEveryBookGetsOneSlotInOrder() {
        let layout = ShelfLayout.make(sections: [books(4, prefix: "r"), books(40)], fittingRows: 3)
        XCTAssertEqual(layout.slots.map(\.index), Array(0..<44))
        XCTAssertEqual(layout.slots.first?.id, "r0")
        XCTAssertEqual(layout.slots.last?.id, "b39")
        XCTAssertEqual(layout.bays.flatMap { Array($0.slots) }, Array(0..<44))
    }

    func testReadsLeftToRightThenDownThenNextBookcase() {
        let layout = ShelfLayout.make(sections: [books(40)], fittingRows: 3)
        XCTAssertEqual(layout.rowsPerBay, 5)
        for (a, b) in zip(layout.slots, layout.slots.dropFirst()) {
            if a.bay == b.bay, a.row == b.row {
                XCTAssertGreaterThan(b.cover.x, a.cover.maxX)
            } else if a.bay == b.bay {
                XCTAssertEqual(b.row, a.row + 1)
                XCTAssertLessThan(b.cover.x, a.cover.x + 0.01 + 3)
            } else {
                XCTAssertEqual(b.bay, a.bay + 1)
                XCTAssertEqual(b.row, 0)
            }
        }
    }

    func testBooksStandInsideTheirBookcaseWithoutOverlap() {
        var mixed = books(30)
        for i in stride(from: 0, to: 30, by: 2) { mixed[i].volumes = i + 1 }
        let layout = ShelfLayout.make(sections: [mixed], fittingRows: 3)
        for slot in layout.slots {
            let bay = layout.bays[slot.bay]
            let right = slot.spines.last.map { $0.x + $0.width } ?? slot.cover.maxX
            XCTAssertGreaterThanOrEqual(slot.cover.x, bay.x)
            XCTAssertLessThanOrEqual(right, bay.maxX + 0.0001)
            XCTAssertEqual(slot.cover.maxY, bay.rows[slot.row].base, accuracy: 0.0001)
            XCTAssertGreaterThan(slot.cover.y, bay.rows[slot.row].top)
        }
        for (i, a) in layout.slots.enumerated() {
            for b in layout.slots[(i + 1)...] where a.bay == b.bay && a.row == b.row {
                XCTAssertFalse(a.cover.intersects(b.cover))
                for s in a.spines { XCTAssertLessThan(s.x + s.width, b.cover.x) }
            }
        }
    }

    /// Hit rects of a row tile it: no dead strip between neighbours, no
    /// point that belongs to two books.
    func testHitRectsTouchButDoNotOverlap() {
        var mixed = books(6)
        mixed[1].volumes = 9
        let layout = ShelfLayout.make(sections: [mixed], fittingRows: 3)
        XCTAssertEqual(layout.slots[0].hit.maxX, layout.slots[1].hit.x, accuracy: 0.0001)
        XCTAssertEqual(layout.slots[1].hit.maxX, layout.slots[2].hit.x, accuracy: 0.0001)
        for slot in layout.slots {
            XCTAssertEqual(layout.slot(atX: slot.cover.midX, y: slot.cover.midY)?.id, slot.id)
            for s in slot.spines {
                XCTAssertEqual(layout.slot(atX: s.x + s.width / 2, y: slot.cover.midY)?.id, slot.id)
            }
        }
        XCTAssertNil(layout.slot(atX: -5, y: 1))
        XCTAssertNil(layout.slot(atX: 1, y: layout.height + 1))
    }

    func testSeriesShowsAsManySpinesAsFitAndNeverMoreThanItHas() {
        let two = ShelfLayout.make(sections: [[ShelfBook(id: "s", volumes: 2)]], fittingRows: 3)
        XCTAssertEqual(two.slots[0].spines.map(\.volume), [2])
        let many = ShelfLayout.make(sections: [[ShelfBook(id: "s", volumes: 80)]], fittingRows: 3)
        XCTAssertGreaterThan(many.slots[0].spines.count, 2)
        XCTAssertLessThan(many.slots[0].spines.count, 10)
        let single = ShelfLayout.make(sections: [[ShelfBook(id: "s", volumes: 1)]], fittingRows: 3)
        XCTAssertTrue(single.slots[0].spines.isEmpty)
    }

    func testSmallLevelIsOneBookcase() {
        for n in 1...15 {
            let layout = ShelfLayout.make(sections: [books(n)], fittingRows: 3)
            XCTAssertEqual(layout.bays.count, 1, "\(n) books")
            XCTAssertGreaterThanOrEqual(layout.rowsPerBay, 3)
        }
        XCTAssertEqual(ShelfLayout.make(sections: [books(16)], fittingRows: 3).bays.count, 2)
    }

    func testEmptyLevelIsAnEmptyBookcase() {
        let layout = ShelfLayout.make(sections: [[], []], fittingRows: 3)
        XCTAssertEqual(layout.bays.count, 1)
        XCTAssertTrue(layout.slots.isEmpty)
        XCTAssertEqual(layout.bays[0].rows.count, 3)
        XCTAssertGreaterThan(layout.width, 0)
    }

    func testSectionsStartOnTheirOwnRowUnderTheirOwnSign() {
        let layout = ShelfLayout.make(sections: [books(2, prefix: "r"), books(30)], fittingRows: 3)
        let first = layout.bays[0]
        XCTAssertEqual(first.signs.map(\.section), [0, 1])
        XCTAssertEqual(first.signs.map(\.opensSection), [true, true])
        XCTAssertEqual(layout.slots[2].row, 1)
        XCTAssertGreaterThan(first.signs[1].y, layout.slots[0].cover.maxY)
        XCTAssertLessThan(first.signs[1].y, layout.slots[2].cover.y)
        XCTAssertEqual(layout.bays[1].signs.map(\.opensSection), [false])
        // The extra sign comes out of the plinth: it never passes the floor.
        let last = first.rows.last!.base + ShelfMetrics.lipHeight
        XCTAssertLessThanOrEqual(last, layout.height - ShelfMetrics.floorHeight)
    }

    // MARK: - Stops

    func testPhoneStopsShowWholeBookcases() {
        let layout = ShelfLayout.make(sections: [books(70)], fittingRows: 3)
        let visible = ShelfMetrics.bayPitch(columns: 3) + ShelfMetrics.postWidth
        let stops = ShelfSnap.stops(visible: visible, layout: layout)
        XCTAssertEqual(stops.count, layout.bays.count)
        for (stop, bay) in zip(stops, layout.bays) {
            XCTAssertLessThanOrEqual(stop, bay.x + 0.0001)
            XCTAssertGreaterThanOrEqual(stop + visible, bay.maxX - 0.0001)
        }
        XCTAssertEqual(stops.last!, layout.width - visible, accuracy: 0.15)
    }

    func testFlickLeavesTheBookcaseItStartedFrom() {
        let layout = ShelfLayout.make(sections: [books(70)], fittingRows: 3)
        let visible = ShelfMetrics.bayPitch(columns: 3) + ShelfMetrics.postWidth
        let stops = ShelfSnap.stops(visible: visible, layout: layout)
        func rest(_ x: CGFloat, from: CGFloat, _ dir: Int) -> CGFloat {
            ShelfSnap.restX(proposed: x, start: from, direction: dir, visible: visible, layout: layout)
        }
        XCTAssertEqual(rest(stops[1] + 0.3, from: stops[1], 1), stops[2])
        XCTAssertEqual(rest(stops[1] - 0.3, from: stops[1], -1), stops[0])
        XCTAssertEqual(rest(stops[1] + 0.3, from: stops[1], 0), stops[1])
        XCTAssertEqual(rest(-3, from: stops[0], -1), stops[0])
        XCTAssertEqual(rest(999, from: stops[2], 1), stops.last)
    }

    func testWallNarrowerThanTheViewIsCentred() {
        let layout = ShelfLayout.make(sections: [books(3)], fittingRows: 3)
        let x = ShelfSnap.restX(proposed: 2, start: 0, direction: 1, visible: 10, layout: layout)
        XCTAssertEqual(x, (layout.width - 10) / 2, accuracy: 0.0001)
    }

    func testVerticalStopsAreRowsOrEnds() {
        let layout = ShelfLayout.make(sections: [books(70)], fittingRows: 3)
        let bay = layout.bays[0]
        let visible: CGFloat = 6.6
        func rest(_ y: CGFloat) -> CGFloat {
            ShelfSnap.restY(proposed: y, visible: visible, bay: bay, height: layout.height)
        }
        XCTAssertEqual(rest(0.2), 0)
        XCTAssertEqual(rest(99), layout.height - visible, accuracy: 0.0001)
        XCTAssertEqual(rest(bay.rows[1].top + 0.1), bay.rows[1].top - 0.02, accuracy: 0.0001)
    }

    func testVisibleBayRange() {
        let layout = ShelfLayout.make(sections: [books(150)], fittingRows: 3)
        XCTAssertEqual(layout.bays.count, 10)
        let third = layout.bays[2]
        XCTAssertEqual(layout.bays(from: third.x + 0.1, to: third.maxX - 0.1), 2..<3)
        XCTAssertEqual(layout.bays(from: third.x + 0.1, to: third.maxX - 0.1, margin: 1), 1..<4)
        XCTAssertEqual(layout.bays(from: -50, to: -40), 0..<1)
        XCTAssertEqual(layout.bays(from: 500, to: 600), 9..<10)
    }

    // MARK: - Signs and thickness

    func testSignRange() {
        XCTAssertEqual(ShelfSign.range(first: "さくら", last: "【たぬき】", numbers: 16...30), "さ 〜 た")
        XCTAssertEqual(ShelfSign.range(first: "作品16", last: "作品30", numbers: 16...30), "16 〜 30")
        XCTAssertEqual(ShelfSign.range(first: "…", last: "z", numbers: 4...4), "4")
    }

    func testThicknessGrowsWithPagesAndIsBounded() {
        XCTAssertLessThan(ShelfThickness.of(pages: 10), ShelfThickness.of(pages: 200))
        XCTAssertEqual(ShelfThickness.of(pages: 100_000), 0.36)
        XCTAssertGreaterThan(ShelfThickness.of(pages: 0), 0)
    }

    func testUnitIsStableAndInRange() {
        XCTAssertEqual(ShelfLayout.unit("a", salt: 3), ShelfLayout.unit("a", salt: 3))
        XCTAssertNotEqual(ShelfLayout.unit("a"), ShelfLayout.unit("b"))
        for i in 0..<200 {
            let u = ShelfLayout.unit("book\(i)", salt: i)
            XCTAssertTrue((0...1).contains(u))
        }
    }
}
