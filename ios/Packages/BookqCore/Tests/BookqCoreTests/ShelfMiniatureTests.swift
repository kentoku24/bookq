import XCTest
@testable import BookqCore

/// One element of the parent stands for one child folder, at any depth.
final class ShelfMiniatureTests: XCTestCase {
    private func leaf(_ name: String, pages: Int = 3) -> TreeNode {
        TreeNode(name: name, type: "folder",
                 children: (0..<pages).map { TreeNode(name: "\($0).jpg", type: "image") })
    }

    private func folder(_ name: String, _ children: [TreeNode]) -> TreeNode {
        TreeNode(name: name, type: "folder", children: children)
    }

    /// The three layouts a library really has.
    func testFormFollowsWhatIsInside() {
        let volumes = (1...12).map { leaf(String(format: "第%02d巻", $0)) }
        // 作品名/第XX巻/x.jpg
        XCTAssertEqual(BrowseModel.shelfForm(folder("作品名", volumes)), .volumes)
        // メイン作品名/サブ作品名/第XX巻/x.jpg
        let main = folder("メイン作品名", [folder("サブ作品名", volumes), folder("外伝", volumes)])
        XCTAssertEqual(BrowseModel.shelfForm(main), .bookcase)
        XCTAssertEqual(BrowseModel.shelfForm(main.children![0]), .volumes)
        // 階層/別の階層/グループ名/作品名/x.jpg
        let group = folder("グループ名", [leaf("蒼い猫"), leaf("遠い灯台"), leaf("最後の魔女")])
        XCTAssertEqual(BrowseModel.shelfForm(group), .bookcase)
        XCTAssertEqual(BrowseModel.shelfForm(folder("別の階層", [group, group])), .bookcase)
        XCTAssertEqual(BrowseModel.shelfForm(group.children![0]), .book)
        // Volumes beside a sub-work: the deeper folder decides.
        XCTAssertEqual(BrowseModel.shelfForm(folder("作品名", volumes + [folder("外伝", volumes)])), .bookcase)
    }

    func testVolumesAreRecognised() {
        for names in [["第1巻", "第2巻"], ["第０１巻", "第０２巻"], ["1", "2", "10"], ["01"],
                      ["vol1", "vol2"], ["Vol.01", "Vol.12"], ["ch-1", "ch-2", "ch-10"],
                      ["Episode 1", "Episode 2"], ["作品名 01", "作品名 02"], ["作品名01", "作品名02"],
                      ["第一話", "第十二話"], ["第1話 はじまり", "第2話 おわり"], ["上", "下"], ["上巻", "下巻"],
                      ["第1巻", "第2巻", "番外編"], ["作品名/第1巻", "作品名/第2巻"], ["(作者) 作品 v03"]] {
            XCTAssertTrue(BrowseModel.areVolumes(names), "\(names)")
        }
    }

    func testWorksOfTheirOwnAreNotVolumes() {
        for names in [["蒼い猫", "遠い灯台"], ["千と千尋", "六本木の夜"], ["三部作", "一話完結"],
                      ["Vagabond", "Chainsaw", "Epilogue"], ["20世紀の猫", "遠い灯台", "最後の魔女"],
                      ["作品 A", "作品 B"], ["下町の猫", "上海"], ["短編"], []] {
            XCTAssertFalse(BrowseModel.areVolumes(names), "\(names)")
        }
    }

    /// Every size of it stands on the board, inside the cover's place,
    /// and fills most of it.
    func testMiniatureStandsOnTheBoardInPlaceOfACover() {
        let layout = ShelfLayout.make(sections: [[ShelfBook(id: "a"), ShelfBook(id: "b")]], fittingRows: 3)
        let cover = layout.slots[1].cover
        for (count, columns) in [(0, 1), (1, 1), (2, 2), (4, 2), (5, 3), (9, 3), (30, 3)] {
            let mini = ShelfMiniature(in: cover, count: count)
            let inside = ShelfMiniature.layout((0..<count).map { ShelfBook(id: "\($0)") }, count: count)
            XCTAssertEqual(mini.columns, columns)
            XCTAssertEqual(inside.slots.count, min(count, columns * columns))
            XCTAssertEqual(inside.bays.count, 1)
            let bay = inside.bays[0]
            XCTAssertEqual(bay.rows.count, columns)
            let body = mini.outer(ShelfRect(
                x: bay.x - ShelfMetrics.postWidth, y: ShelfMetrics.topMargin - ShelfMiniature.crown,
                width: bay.innerWidth + 2 * ShelfMetrics.postWidth,
                height: bay.rows[columns - 1].base + ShelfMetrics.lipHeight
                    - ShelfMetrics.topMargin + ShelfMiniature.crown))
            XCTAssertEqual(body.maxY, cover.maxY, accuracy: 1e-9)
            XCTAssertEqual(body.midX, cover.midX, accuracy: 1e-9)
            XCTAssertGreaterThanOrEqual(body.x, cover.x - 1e-9)
            XCTAssertGreaterThanOrEqual(body.y, cover.y - 1e-9)
            XCTAssertGreaterThan(body.width * body.height, 0.85 * cover.width * cover.height)
            let back = mini.inner(mini.outer(cover))
            XCTAssertEqual(back.x, cover.x, accuracy: 1e-9)
            XCTAssertEqual(back.height, cover.height, accuracy: 1e-9)
        }
    }

    /// Walking up to the bookcase ends in front of the real one: the same
    /// books in the same places, whatever the screen fits.
    func testMiniatureHoldsWhatTheLevelStartsWith() {
        for count in [1, 3, 4, 7, 40] {
            let books = (0..<count).map { ShelfBook(id: "b\($0)", volumes: $0 % 4 == 0 ? 9 : 0) }
            let inside = ShelfMiniature.layout(Array(books.prefix(ShelfMiniature.capacity)), count: count)
            for fitting in 1...5 {
                let level = ShelfLayout.make(sections: [books], columns: ShelfMetrics.columns(for: count),
                                             fittingRows: fitting)
                XCTAssertFalse(inside.slots.isEmpty)
                for (small, real) in zip(inside.slots, level.slots) {
                    XCTAssertEqual(small.id, real.id)
                    XCTAssertEqual(small.cover, real.cover)
                    XCTAssertEqual(small.spines, real.spines)
                }
                XCTAssertGreaterThanOrEqual(level.bays[0].rows.count, inside.bays[0].rows.count)
            }
        }
    }

    func testArrivalIsTheStartOrTheMiddleOfASmallLevel() {
        let many = ShelfMiniature.arrival(count: 200, width: 4.3, height: 7, fittingRows: 3)
        XCTAssertEqual(many.x, 0)
        XCTAssertEqual(many.y, 0)
        let wide = ShelfMiniature.arrival(count: 5, width: 10, height: 7, fittingRows: 3)
        XCTAssertLessThan(wide.x, 0)
        XCTAssertEqual(wide.midX, ShelfLayout.make(sections: [[ShelfBook(id: "a")]], fittingRows: 3).width / 2,
                       accuracy: 1e-9)
    }
}
