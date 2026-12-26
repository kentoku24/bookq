import XCTest
@testable import BookqCore

/// Server paths are compared by bytes: NFC "ガ" and NFD "カ" + U+3099 are
/// two folders on the (Linux) server, though Swift's `String ==` calls
/// them equal.
final class ServerPathTests: XCTestCase {
    private let nfc = "\u{30AC}"            // ガ
    private let nfd = "\u{30AB}\u{3099}"    // カ + combining dakuten

    private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

    func testSwiftStringFoldsTheTwoSpellings() {
        // The premise: what every String-keyed store used to do.
        XCTAssertEqual(nfc, nfd)
        XCTAssertEqual(Set([nfc, nfd]).count, 1)
        XCTAssertTrue((nfd + "/p.jpg").hasPrefix(nfc + "/"))
    }

    func testComparisonsAreByBytes() {
        XCTAssertTrue(ServerPath.same("a/" + nfc, "a/" + nfc))
        XCTAssertFalse(ServerPath.same("a/" + nfc, "a/" + nfd))
        XCTAssertTrue(ServerPath.isDescendant(nfd + "/p.jpg", of: nfd))
        XCTAssertFalse(ServerPath.isDescendant(nfd + "/p.jpg", of: nfc))
        XCTAssertFalse(ServerPath.isDescendant(nfd, of: nfd), "itself is not a descendant")
        XCTAssertFalse(ServerPath.isDescendant("ab", of: "a"), "only at a /")
        XCTAssertTrue(ServerPath.isSameOrDescendant(nfd, of: nfd))
        XCTAssertFalse(ServerPath.isSameOrDescendant(nfd, of: nfc))
        // "" + "/" semantics of the hasPrefix it replaces.
        XCTAssertFalse(ServerPath.isDescendant("a", of: ""))
        XCTAssertTrue(ServerPath.isDescendant("/a", of: ""))
    }

    func testRelativeCutsOnBytes() {
        XCTAssertEqual(ServerPath.relative("W/" + nfd + "/p.jpg", under: "W").map(bytes),
                       bytes(nfd + "/p.jpg"))
        XCTAssertNil(ServerPath.relative(nfd + "/p.jpg", under: nfc))
        // A combining mark right after the "/" belongs to the remainder.
        XCTAssertEqual(ServerPath.relative("a/\u{3099}b", under: "a").map(bytes),
                       bytes("\u{3099}b"))
    }

    func testParentAncestorsComponents() {
        XCTAssertEqual(bytes(ServerPath.parent(of: nfd + "/v1")), bytes(nfd))
        XCTAssertEqual(ServerPath.parent(of: "solo"), "")
        XCTAssertEqual(ServerPath.ancestors(of: "a/b/c"), ["a", "a/b"])
        XCTAssertEqual(ServerPath.ancestors(of: "a"), [])
        XCTAssertEqual(ServerPath.ancestors(of: nfd + "/x").map(bytes), [bytes(nfd)])
        XCTAssertEqual(ServerPath.components("/a//b/"), ["", "a", "", "b", ""])
        XCTAssertEqual(ServerPath.components("/a//b/", omittingEmpty: true), ["a", "b"])
        XCTAssertEqual(ServerPath.components(""), [""])
        // A Character split keeps "/" + U+3099 together; bytes do not.
        XCTAssertEqual("a/\u{3099}b".split(separator: "/").count, 1)
        XCTAssertEqual(ServerPath.components("a/\u{3099}b").map(bytes),
                       [bytes("a"), bytes("\u{3099}b")])
    }

    func testKeyIsAsciiAndByteExact() {
        XCTAssertEqual(ServerPath.key("Series/vol 1"), "Series/vol 1", "ASCII is its own key")
        XCTAssertEqual(ServerPath.key("100%"), "100%25")
        XCTAssertEqual(ServerPath.key(nfc), "%E3%82%AC")
        XCTAssertEqual(ServerPath.key(nfd), "%E3%82%AB%E3%82%99")
        XCTAssertEqual(ServerPath.key("a\tb"), "a%09b")
        XCTAssertNotEqual(ServerPath.key("S/" + nfc), ServerPath.key("S/" + nfd))
        for path in ["", "Series/vol1", "100%", "100%25", "S/" + nfc, "S/" + nfd,
                     "a/\u{3099}b", "絵本 🐈/第1話"] {
            let key = ServerPath.key(path)
            XCTAssertTrue(key.utf8.allSatisfy { $0 < 0x80 }, key)
            XCTAssertEqual(ServerPath.path(forKey: key).map(bytes), bytes(path), path)
        }
    }

    func testMalformedKeysAreRejected() {
        XCTAssertNil(ServerPath.path(forKey: "100%"), "stray %")
        XCTAssertNil(ServerPath.path(forKey: "%e3%82%ac"), "lower-case hex is not ours")
        XCTAssertNil(ServerPath.path(forKey: "%41"), "needless escape: A is its own key")
        XCTAssertNil(ServerPath.path(forKey: "%FF"), "not UTF-8")
        XCTAssertNil(ServerPath.path(forKey: nfc), "raw non-ASCII is not a key")
        XCTAssertNil(ServerPath.path(forKey: "%E3%82"), "truncated sequence")
    }

    func testKeyMapAndSetKeepBothSpellings() {
        XCTAssertNotEqual(ServerPathKey(nfc), ServerPathKey(nfd))
        XCTAssertEqual(Set([ServerPathKey(nfc), ServerPathKey(nfd), ServerPathKey(nfc)]).count, 2)

        var map: ServerPathMap<Int> = [:]
        map[nfc] = 1
        map[nfd] = 2
        XCTAssertEqual(map.count, 2)
        XCTAssertEqual(map[nfc], 1)
        XCTAssertEqual(map[nfd], 2)
        XCTAssertEqual(Set(map.keys.map(bytes)), Set([bytes(nfc), bytes(nfd)]),
                       "iteration hands back each path's own bytes")
        map[nfc, default: 0] += 10
        XCTAssertEqual(map[nfc], 11)
        XCTAssertEqual(map.removeValue(forKey: nfd), 2)
        XCTAssertNil(map[nfd])
        XCTAssertEqual(map.count, 1)
        let literal: ServerPathMap<Int> = ["a": 1, "a": 2]
        XCTAssertEqual(literal["a"], 2, "a repeated literal key keeps the last value")

        var set: ServerPathSet = [nfc]
        XCTAssertFalse(set.contains(nfd))
        XCTAssertTrue(set.insert(nfd))
        XCTAssertFalse(set.insert(nfd))
        XCTAssertEqual(set.count, 2)
        XCTAssertEqual(set.remove(nfc).map(bytes), bytes(nfc))
        XCTAssertEqual(Array(set).map(bytes), [bytes(nfd)])
        XCTAssertEqual(ServerPathSet([nfc, nfd, nfc]).count, 2)
    }

    // MARK: - Tree lookup

    private func folder(_ name: String, _ pages: [String]) -> TreeNode {
        TreeNode(name: name, type: "folder",
                 children: pages.map { TreeNode(name: $0, type: "image") })
    }

    func testNodeLookupTellsSiblingsApart() {
        let roots = [TreeNode(name: "S", type: "folder", children: [
            folder(nfc, ["c.jpg"]),
            folder(nfd, ["d1.jpg", "d2.jpg"]),
        ])]
        XCTAssertEqual(BrowseModel.node(at: "S/" + nfc, in: roots)?.children?.count, 1)
        XCTAssertEqual(BrowseModel.node(at: "S/" + nfd, in: roots)?.children?.count, 2)
        let level = BrowseModel.folders(at: "S", in: roots)
        XCTAssertEqual(level.map { bytes($0.path) }, [bytes("S/" + nfc), bytes("S/" + nfd)])
        // Top level as well.
        let top = [folder(nfc, ["c.jpg"]), folder(nfd, ["d1.jpg", "d2.jpg"])]
        XCTAssertEqual(BrowseModel.node(at: nfd, in: top)?.children?.count, 2)
    }

    func testReaderChaptersOpenTheSiblingThatWasTapped() {
        // Depth >= 2, so sibling leaves concatenate into chapters.
        let roots = [TreeNode(name: "A", type: "folder", children: [
            TreeNode(name: "S", type: "folder", children: [
                folder(nfc, ["c.jpg"]),
                folder(nfd, ["d1.jpg", "d2.jpg"]),
            ]),
        ])]
        let (chapters, cross) = ReaderWork.chapters(for: "A/S/" + nfd, in: roots)
        XCTAssertTrue(cross)
        XCTAssertEqual(chapters.map { bytes($0.fullPath) },
                       [bytes("A/S/" + nfc), bytes("A/S/" + nfd)])
        XCTAssertEqual(chapters.map { $0.images.count }, [1, 2])
        // A single top-level leaf: the tapped spelling's own pages.
        let top = [folder(nfc, ["c.jpg"]), folder(nfd, ["d1.jpg", "d2.jpg"])]
        let (solo, _) = ReaderWork.chapters(for: nfd, in: top)
        XCTAssertEqual(solo.map { $0.images.count }, [2])
        XCTAssertEqual(solo.first?.images.first.map { bytes($0.folder) }, bytes(nfd))
    }

    func testScrollMemoryKeepsLevelsApart() {
        var memory = BrowseScrollMemory()
        let a = BrowseScrollAnchor(entries: [.init(id: "x", top: 1)])
        let b = BrowseScrollAnchor(entries: [.init(id: "y", top: 2)])
        memory.save(a, level: nfc, scope: "h|e")
        memory.save(b, level: nfd, scope: "h|e")
        XCTAssertEqual(memory.anchor(level: nfc, scope: "h|e"), a)
        XCTAssertEqual(memory.anchor(level: nfd, scope: "h|e"), b)
    }

    func testPairChapterRunsStopAtTheOtherSpelling() {
        // NFC and NFD siblings sort next to each other: two chapters.
        func spread(_ i: Int, _ folder: String) -> PairSpread {
            PairSpread(id: "s\(i)", chapterFolder: folder,
                       right: PairPageRef(folder: folder, name: "p\(i).jpg"))
        }
        let table = [spread(0, "S/" + nfc), spread(1, "S/" + nfc),
                     spread(2, "S/" + nfd), spread(3, "S/" + nfd)]
        XCTAssertEqual(PairModel.chapterRange(in: table, index: 1).map { [$0.lo, $0.hi] }, [0, 1])
        XCTAssertEqual(PairModel.chapterRange(in: table, index: 2).map { [$0.lo, $0.hi] }, [2, 3])
    }

    func testImageURLsKeepTheBytes() {
        XCTAssertEqual(ImageURL.encodePath("S/" + nfc + "/p.jpg"), "S/%E3%82%AC/p.jpg")
        XCTAssertEqual(ImageURL.encodePath("S/" + nfd + "/p.jpg"), "S/%E3%82%AB%E3%82%99/p.jpg")
        // JS split("/") parity: the "/" before a combining mark separates.
        XCTAssertEqual(ImageURL.encodePath("a/\u{3099}b"), "a/%E3%82%99b")
    }
}
