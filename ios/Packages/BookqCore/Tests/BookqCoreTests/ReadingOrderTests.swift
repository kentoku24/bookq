import XCTest
@testable import BookqCore

/// `ReadingOrder` — the volumes read on through from an opened one, and the
/// words between them and after the last.
final class ReadingOrderTests: XCTestCase {
    private func volume(_ name: String, pages: Int = 2) -> TreeNode {
        folder(name, (0..<pages).map { TreeNode(name: "p\($0).jpg", type: "image") })
    }

    private func folder(_ name: String, _ children: [TreeNode]) -> TreeNode {
        TreeNode(name: name, type: "folder", children: children)
    }

    /// The order around `path`; the volumes in `broken` have no pages in the
    /// tree, as the server lists them.
    private func order(_ path: String, _ roots: [TreeNode], broken: ServerPathSet = [],
                       hidden: ServerPathSet = []) -> ReadingOrder {
        ReadingOrder(for: path, in: roots, isBroken: { broken.contains($0) },
                     isVisible: { !hidden.contains($0) })
    }

    private func paths(_ order: ReadingOrder) -> [String] { order.chapters.map(\.fullPath) }

    /// S with these volumes; those whose name begins with "×" are broken.
    private func series(_ names: String..., opening opened: String) -> ReadingOrder {
        let broken = names.filter { $0.hasPrefix("×") }.map { String($0.dropFirst()) }
        let nodes = names.map { $0.hasPrefix("×") ? volume(String($0.dropFirst()), pages: 0) : volume($0) }
        return order("S/" + opened, [folder("S", nodes)],
                     broken: ServerPathSet(broken.map { "S/" + $0 }))
    }

    // MARK: - Volumes

    func testVolumesOfOneFolderFollowEachOther() {
        let series = [folder("S", [volume("v1"), volume("v2"), folder("sub", [volume("x"), volume("y")])])]
        XCTAssertEqual(paths(order("S/v1", series)), ["S/v1", "S/v2"])
        XCTAssertEqual(paths(order("S/v2", series)), ["S/v1", "S/v2"])
        XCTAssertEqual(paths(order("S/sub/x", series)), ["S/sub/x", "S/sub/y"])

        // The server folds a folder that holds nothing but another into it.
        let pagesBelow = [folder("S", [volume("v1"),
                                       folder("sub", [TreeNode(name: "x/1.png", type: "image")])])]
        let withSub = order("S/v1", pagesBelow)
        XCTAssertEqual(paths(withSub), ["S/v1", "S/sub"])
        XCTAssertEqual(withSub.chapters[1].images, [PageRef(name: "x/1.png", folder: "S/sub")])
        let foldedNames = order("S/inner/a", [folder("S", [volume("inner/a"), volume("inner/b")])])
        XCTAssertEqual(paths(foldedNames), ["S/inner/a", "S/inner/b"])
        XCTAssertEqual(foldedNames.chapters.map(\.name), ["a", "b"], "named as their tiles")

        let deep = order("A/B/c2", [folder("A", [folder("B", [volume("c1", pages: 3), volume("c2")])])])
        XCTAssertEqual(paths(deep), ["A/B/c1", "A/B/c2"])
        XCTAssertEqual(deep.chapters[0].images.map(\.name), ["p0.jpg", "p1.jpg", "p2.jpg"])

        XCTAssertEqual(paths(order("X", [volume("X"), volume("Y")])), ["X"])
        XCTAssertEqual(paths(order("X/v1", [volume("X/v1"), volume("X/v2")])), ["X/v1"],
                       "folded at the top of the library, still two works")

        let mixed = TreeNode(name: "a", type: "folder",
                             children: [TreeNode(name: "p.jpg", type: "image"), volume("deeper")])
        let alone = order("M/a", [folder("M", [volume("0"), mixed, volume("b")])])
        XCTAssertEqual(paths(alone), ["M/a"])
        XCTAssertEqual(alone.chapters[0].images, [PageRef(name: "p.jpg", folder: "M/a")])
        XCTAssertEqual(paths(order("M/b", [folder("M", [volume("0"), mixed, volume("b")])])),
                       ["M/0", "M/b"])
    }

    /// Not known to be broken, a volume without pages is no volume and not
    /// spoken of either.
    func testAVolumeWithoutPagesIsPassedOverInSilence() {
        let tree = [folder("S", [volume("v1"), volume("empty", pages: 0), volume("v2")])]
        let around = order("S/v1", tree)
        XCTAssertEqual(paths(around), ["S/v1", "S/v2"])
        XCTAssertEqual(around.skipped(between: "S/v1", and: "S/v2"), [])
        // Opened itself, its pages are asked for; no other volume stands in.
        let empty = order("S/empty", tree)
        XCTAssertEqual(paths(empty), ["S/empty"])
        XCTAssertEqual(empty.chapters[0].images, [])
        XCTAssertEqual(paths(order("S/gone", tree)), ["S/gone"])
    }

    /// On the server the two spellings of ガ are two volumes.
    func testNormalizationVariantsAreTwoVolumes() {
        let nfc = "\u{30AC}", nfd = "\u{30AB}\u{3099}"
        let both = order("S/" + nfd, [folder("S", [volume(nfc), volume(nfd, pages: 5)])],
                         broken: ["S/" + nfc])
        XCTAssertEqual(paths(both).map { Array($0.utf8) }, [Array("S/\(nfd)".utf8)])
        XCTAssertEqual(both.chapters.map(\.images.count), [5])
    }

    // MARK: - Words

    func testSkippedVolumesAreWordedByCount() {
        let expected = [
            ("第4巻", "第6巻（第5巻は開けません）"),
            ("第3巻", "第6巻（第4巻と第5巻は開けません）"),
            ("第2巻", "第6巻（第3巻ほか2冊は開けません）"),
        ]
        let orders = [
            series("第4巻", "×第5巻", "第6巻", opening: "第4巻"),
            series("第3巻", "×第4巻", "×第5巻", "第6巻", opening: "第3巻"),
            series("第2巻", "×第3巻", "×第4巻", "×第5巻", "第6巻", opening: "第2巻"),
        ]
        for (order, (from, words)) in zip(orders, expected) {
            let on = order.skipped(between: "S/" + from, and: "S/第6巻")
            XCTAssertEqual(ReadingOrder.arrival(at: "第6巻", past: on), words)
            XCTAssertEqual(order.skipped(between: "S/第6巻", and: "S/" + from), on, "and back")
        }
        XCTAssertEqual(ReadingOrder.arrival(at: "第6巻", past: []), "第6巻")

        let two = series("×a", "b", "×c", "d", "×e", "f", "×g", opening: "d")
        XCTAssertEqual(two.skipped(between: "S/b", and: "S/f"), ["c", "e"])
        XCTAssertEqual(two.skipped(between: "S/d", and: "S/d"), [])
        XCTAssertEqual(two.skipped(between: "S/b", and: "S/c"), [], "c is not in the order")
        XCTAssertEqual(two.chapters(after: "S/b").map(\.name), ["d", "f"])
        XCTAssertEqual(two.chapters(after: "S/f"), [])
        XCTAssertEqual(two.chapters(after: "S/c"), [], "c is not in the order")
    }

    func testEndingIsWordedByWhatFollows() {
        let more = "続きが届いたら、棚のこの作品に並びます"
        let hint = "もう一度めくると棚に戻ります"
        func check(_ order: ReadingOrder, _ title: String, _ note: String?, line: UInt = #line) {
            let ending = order.ending(after: order.chapters.last?.fullPath ?? "")
            XCTAssertEqual(ending.title, title, line: line)
            XCTAssertEqual(ending.note, note, line: line)
            XCTAssertEqual(ending.hint, hint, line: line)
            XCTAssertEqual(ending.lines, [title] + (note.map { [$0] } ?? []) + [hint], line: line)
        }
        check(series("第1巻", opening: "第1巻"), "Sを読み終えました", nil)
        check(series("第1巻", "第2巻", opening: "第1巻"), "第2巻まで読みました", more)
        check(series("第1巻", "×第2巻", opening: "第1巻"), "第1巻まで読みました",
              "第2巻はファイルが壊れていて開けません")
        check(series("第1巻", "×第2巻", "×第3巻", "×第4巻", opening: "第1巻"), "第1巻まで読みました",
              "第2巻ほか2冊はファイルが壊れていて開けません")
        check(series("×第1巻", "第2巻", opening: "第2巻"), "Sを読み終えました", nil)

        check(order("A/B/第1巻", [folder("A", [folder("B", [volume("第1巻")])])]),
              "Bを読み終えました", nil)
        check(order("Other", [volume("Other"), volume("Another")]), "Otherを読み終えました", nil)
        check(order("", [TreeNode(name: "p.jpg", type: "image")]), "読み終えました", nil)
    }

    /// A, hidden B, C, hidden and broken D.
    func testHiddenVolumesLeaveNoTrace() {
        let tree = [folder("S", [volume("A"), volume("B"), volume("C"), volume("D", pages: 0)])]
        let normal = order("S/A", tree, broken: ["S/D"], hidden: ["S/B", "S/D"])
        XCTAssertEqual(paths(normal), ["S/A", "S/C"])
        let skipped = normal.skipped(between: "S/A", and: "S/C")
        XCTAssertEqual(ReadingOrder.arrival(at: "C", past: skipped), "C")
        XCTAssertEqual(normal.ending(after: "S/C").lines,
                       ["Cまで読みました", "続きが届いたら、棚のこの作品に並びます",
                        "もう一度めくると棚に戻ります"])

        // Only C left to see: nothing tells that there is more.
        let one = order("S/C", tree, broken: ["S/D"], hidden: ["S/A", "S/B", "S/D"])
        XCTAssertEqual(paths(one), ["S/C"])
        XCTAssertEqual(one.ending(after: "S/C").title, "Sを読み終えました")

        // The opened volume is read whatever the judgment says of it.
        XCTAssertEqual(paths(order("S/B", tree, hidden: ["S/B"])), ["S/A", "S/B", "S/C"])
        XCTAssertEqual(paths(order("S/B", tree, broken: ["S/B"])), ["S/A", "S/B", "S/C"])
    }
}
