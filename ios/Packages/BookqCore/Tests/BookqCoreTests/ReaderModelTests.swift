import XCTest
@testable import BookqCore

/// Mirrors the spread/chapter semantics of app.js + spread.js.
final class ReaderModelTests: XCTestCase {

    private func pages(_ folder: String, _ names: [String]) -> [PageRef] {
        names.map { PageRef(name: $0, folder: folder) }
    }

    private func chapter(_ name: String, _ path: String, _ n: Int) -> ReaderChapter {
        ReaderChapter(name: name, fullPath: path,
                      images: pages(path, (1...n).map { "p\($0).png" }))
    }

    private func node(_ name: String, _ children: [TreeNode] = []) -> TreeNode {
        TreeNode(name: name, type: "folder", children: children)
    }

    private func img(_ name: String) -> TreeNode {
        TreeNode(name: name, type: "image", children: nil)
    }

    // MARK: - spreads

    func testSingleModeOnePagePerSpread() {
        let w = ReaderWork.assemble(clickedPath: "a",
                                    chapters: [chapter("a", "a", 5)],
                                    pageMode: .single)
        XCTAssertEqual(w.spreads, [[0], [1], [2], [3], [4]])
        XCTAssertEqual(w.realCount, 5)
    }

    func testSpreadModeOffset0Pairs() {
        let w = ReaderWork.assemble(clickedPath: "a",
                                    chapters: [chapter("a", "a", 5)],
                                    pageMode: .spread)
        XCTAssertEqual(w.spreads, [[0, 1], [2, 3], [4]])
    }

    func testSpreadOf() {
        let w = ReaderWork.assemble(clickedPath: "a",
                                    chapters: [chapter("a", "a", 5)],
                                    pageMode: .spread)
        XCTAssertEqual(w.spreadOf(3), 1)
    }


    // MARK: - chapters + spacers

    func testCrossChapterBoundariesEvenNoSpacers() {
        // chapter0 has 4 images → chapter1 already aligned (even) in offset0
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 4),
                                               chapter("02", "w/02", 3)],
                                    pageMode: .spread)
        XCTAssertEqual(w.boundaries, [0, 4])
        XCTAssertEqual(w.images.count, 7)
        XCTAssertEqual(w.images.filter(\.isSpacer).count, 0)
        XCTAssertEqual(w.spreads, [[0, 1], [2, 3], [4, 5], [6]])
    }

    func testCrossChapterSpacerPadsOddBoundary() {
        // chapter0 has 3 → chapter1 starts at idx 3 (odd) → 1 spacer pad
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 4)],
                                    pageMode: .spread)
        XCTAssertEqual(w.images.count, 8)          // +1 spacer
        XCTAssertTrue(w.images[3].isSpacer)
        XCTAssertEqual(w.boundaries, [0, 4])
        XCTAssertEqual(w.spreads, [[0, 1], [2], [4, 5], [6, 7]])
        XCTAssertEqual(w.realCount, 7)
        XCTAssertEqual(w.realIndex(at: 4), 3)
    }

    func testCrossChapterThreeChaptersCumulativePadsOffset0() {
        // #441: cumulative pads (3/3/2 pages, offset 0) — the old web
        // double-count dropped the second spacer (boundaries [0,4,7]).
        // Contract: spacers before c1 and c2 → boundaries [0,4,8].
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 3),
                                               chapter("03", "w/03", 2)],
                                    pageMode: .spread)
        XCTAssertEqual(w.boundaries, [0, 4, 8])
        XCTAssertTrue(w.images[3].isSpacer)
        XCTAssertTrue(w.images[7].isSpacer)
        XCTAssertEqual(w.images.count, 10)
        XCTAssertEqual(w.spreads, [[0, 1], [2], [4, 5], [6], [8, 9]])
    }

    /// Two chapters of one volume. The drawing on the last page of the first
    /// seems to run on into the second, which has no cover of its own.
    func testPairsNeverCrossAChapter() {
        let chapters = [chapter("01", "w/01", 3), chapter("02", "w/02", 4)]
        var facts = BookFacts(
            path: "w",
            parts: chapters.map { .init(path: $0.fullPath, title: $0.name, pages: $0.images.count) },
            pages: chapters.flatMap(\.images).map { PageFacts(name: $0.name, width: 1000, height: 1422) })
        facts.pages[2].join = 4
        /// Without the spacers: `realIndex`.
        func spreads(clicked: Int, isKnown: Bool) -> [[Int]] {
            let work = ReaderWork.assemble(clickedPath: chapters[clicked].fullPath, chapters: chapters,
                                           pageMode: .spread)
            var evidence = PairEvidence()
            if isKnown {
                for c in chapters.indices { evidence.learn(from: facts, chapter: c, of: work) }
            }
            return work.regrouped(evidence: evidence).spreads.map { $0.map(work.realIndex(at:)) }
        }
        for clicked in 0...1 {
            XCTAssertEqual(spreads(clicked: clicked, isKnown: true), [[0], [1, 2], [3, 4], [5, 6]])
            XCTAssertEqual(spreads(clicked: clicked, isKnown: false), [[0, 1], [2], [3, 4], [5, 6]])
        }
    }

    /// On single pages, which two would lie open side by side.
    func testOpeningsOnSinglePages() {
        let chapters = [chapter("01", "w/01", 3), chapter("02", "w/02", 2)]
        let work = ReaderWork.assemble(clickedPath: "w/01", chapters: chapters, pageMode: .single)
        /// The turns within an opening, by the spread they start from.
        func within(_ work: ReaderWork) -> [Int] {
            work.spreads.indices.filter { s in
                XCTAssertEqual(work.isOneOpening(s, s + 1), work.isOneOpening(s + 1, s))
                return work.isOneOpening(s, s + 1)
            }
        }
        XCTAssertEqual(work.spreads, [[0], [1], [2], [4], [5]])
        XCTAssertEqual(within(work), [0, 3], "0 1 | 2 | 4 5")
        XCTAssertFalse(work.isOneOpening(0, 0))
        XCTAssertFalse(work.isOneOpening(0, 2))
        XCTAssertFalse(work.isOneOpening(-1, 0))

        var evidence = PairEvidence()
        evidence.pins[1] = .together
        XCTAssertEqual(within(work.regrouped(evidence: evidence)), [1, 3], "0 | 1 2 | 4 5")
        XCTAssertEqual(within(work.regrouped(longStrips: [1])), [3], "a long strip is alone")
        XCTAssertEqual(within(work.withMode(.spread)), [], "a spread is the whole opening")
    }

    /// Half-measured pages lean only because their partners are still to
    /// come, and a page the server does not know of is no partner either.
    func testOnlyWhatIsCertainCounts() {
        let work = ReaderWork.assemble(clickedPath: "a", chapters: [chapter("a", "a", 6)],
                                       pageMode: .spread)
        func spreads(complete: Bool, names: [Int]) -> [[Int]] {
            let facts = BookFacts(path: "a", complete: complete, pages: names.map {
                PageFacts(name: "p\($0).png", width: 1000, height: 1422, join: $0 == 3 ? 4 : 0)
            })
            var evidence = PairEvidence()
            evidence.learn(from: facts, chapter: 0, of: work)
            return work.regrouped(evidence: evidence).spreads
        }
        XCTAssertEqual(spreads(complete: true, names: Array(1...6)), [[0], [1], [2, 3], [4, 5]])
        XCTAssertEqual(spreads(complete: false, names: Array(1...6)), [[0], [1, 2], [3, 4], [5]])
        XCTAssertEqual(spreads(complete: true, names: [1, 2, 3, 5, 6]), [[0], [1, 2], [3, 4], [5]])
    }

    /// Read on into chapters that came later: as if they had been there, and
    /// nothing before them moves.
    func testAppendedChaptersMoveNothing() {
        for (pages, mode, pin) in [2, 3].flatMap({ n in
            [(n, ReaderPageMode.single, nil), (n, .spread, nil), (n, .spread, PagePin.apart)]
        }) {
            let what = "\(pages) pages, \(mode), \(String(describing: pin)) first"
            let all = [chapter("a", "S/a", pages), chapter("b", "S/b", 3),
                       chapter("c", "S/c", 1), chapter("d", "S/d", 2)]
            func work(_ chapters: some Collection<ReaderChapter>) -> ReaderWork {
                var evidence = PairEvidence()
                evidence.pins[0] = pin
                return .assemble(clickedPath: "S/a", chapters: Array(chapters), pageMode: mode)
                    .regrouped(evidence: evidence)
            }
            XCTAssertEqual(work(all.prefix(2)).appending(Array(all.suffix(2))), work(all), what)

            let alone = work(all.prefix(1))
            let longer = alone.appending(Array(all.dropFirst()))
            XCTAssertEqual(Array(longer.images.prefix(pages)), alone.images, what)
            XCTAssertEqual(Array(longer.spreads.prefix(alone.spreads.count)), alone.spreads, what)
            XCTAssertEqual(longer.realCount, pages + 6, what)
            XCTAssertEqual(longer.images.indices.map(longer.realIndex(at:)).filter { $0 >= 0 },
                           Array(0..<(pages + 6)), what)
            for (i, chapter) in all.enumerated() {
                let first = longer.resumeGlobalIndex(chapterIdx: i, localIdx: 0)
                XCTAssertEqual(longer.images[first], chapter.images[0], what)
                XCTAssertEqual(longer.chapterInfo(at: first).chapterIdx, i, what)
                XCTAssertEqual(longer.spreads[longer.spreadOf(first)].first, first, what)
            }
        }
    }

    /// [0, 1][2] and, past the spacer 3, [4, 5].
    func testWhichPagesShowTheEndOfTheirChapter() {
        let two = ReaderWork.assemble(clickedPath: "w/01",
                                      chapters: [chapter("01", "w/01", 3), chapter("02", "w/02", 2)],
                                      pageMode: .spread)
        XCTAssertEqual(two.images.indices.filter(two.showsChapterEnd(at:)), [2, 4, 5])
        XCTAssertFalse(two.showsChapterEnd(at: 9))
        let one = ReaderWork.assemble(clickedPath: "b", chapters: [chapter("b", "b", 3)], pageMode: .single)
        XCTAssertEqual(one.images.indices.filter(one.showsChapterEnd(at:)), [2])
    }

    func testChapterInfoLocalIndex() {
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 4)],
                                    pageMode: .spread)
        // boundaries [0,4] (1 spacer); global 5 → chapter1 local 1
        let info = w.chapterInfo(at: 5)
        XCTAssertEqual(info.chapterIdx, 1)
        XCTAssertEqual(info.name, "02")
        XCTAssertEqual(info.localIdx, 1)
        // global 2 → chapter0 local 2
        XCTAssertEqual(w.chapterInfo(at: 2).localIdx, 2)
    }

    func testResumeGlobalIndexChapterLocal() {
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 4)],
                                    pageMode: .spread)
        // saved.page=2 on chapter1 → boundaries[1]+2 = 6
        XCTAssertEqual(w.resumeGlobalIndex(chapterIdx: 1, localIdx: 2), 6)
        // out-of-range clamps to chapter start
        XCTAssertEqual(w.resumeGlobalIndex(chapterIdx: 1, localIdx: 99), 4)
        XCTAssertEqual(w.resumeGlobalIndex(chapterIdx: 0, localIdx: -1), 0)
    }

    // MARK: - siblingLeaves + chapters

    func testSiblingLeavesFindsParentChildren() {
        // parent "g/w" holds leaf folders 01/02 plus a subfolder.
        // Depth >= 2 required (SIBLING_AUTOLOAD_MIN_DEPTH parity, #274):
        // the same shape at depth 1 ("w/01") returns nil — see
        // testShallowDepthHasNoSiblings.
        let tree = [node("g", [
            node("w", [
                node("01", [img("p1.png"), img("p2.png")]),
                node("02", [img("p1.png")]),
                node("sub", [node("x", [img("a.png")])]),
            ]),
        ])]
        let sibs = ReaderWork.siblingLeaves(of: "g/w/01", in: tree)
        XCTAssertEqual(sibs?.map(\.path), ["g/w/01", "g/w/02", "g/w/sub"])
        let (list, cross) = ReaderWork.chapters(for: "g/w/01", in: tree)
        XCTAssertTrue(cross)
        XCTAssertEqual(list.map(\.fullPath), ["g/w/01", "g/w/02"])
        XCTAssertEqual(list[0].images.count, 2)
    }

    func testShallowDepthHasNoSiblings() {
        // Raw depth < 2 never concatenates (web/server parity, #274) even
        // when leaf siblings exist side by side.
        let tree = [node("w", [
            node("01", [img("p1.png"), img("p2.png")]),
            node("02", [img("p1.png")]),
        ])]
        XCTAssertNil(ReaderWork.siblingLeaves(of: "w/01", in: tree))
        let (list, cross) = ReaderWork.chapters(for: "w/01", in: tree)
        XCTAssertFalse(cross)
        XCTAssertEqual(list.map(\.fullPath), ["w/01"])
        XCTAssertEqual(list[0].images.count, 2)
    }

    func testTopLevelNodeHasNoSiblings() {
        let tree = [node("a", [img("p.png")]), node("b", [img("q.png")])]
        XCTAssertNil(ReaderWork.siblingLeaves(of: "a", in: tree))
        let (list, cross) = ReaderWork.chapters(for: "a", in: tree)
        XCTAssertFalse(cross)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].images.count, 1)
    }

    func testMixedSelfFolderDisablesCross() {
        // "w/01" holds an image AND a subfolder → mixed → single chapter
        let tree = [node("w", [
            node("01", [img("p1.png"), node("extra", [img("e.png")])]),
            node("02", [img("p1.png")]),
        ])]
        let (list, cross) = ReaderWork.chapters(for: "w/01", in: tree)
        XCTAssertFalse(cross)
        XCTAssertEqual(list[0].images.count, 1)   // direct images only
    }

    // MARK: - chapter spread range (getChapterSpreadRange)

    func testChapterSpreadRangeSingleChapterIsFullBook() {
        let w = ReaderWork.assemble(clickedPath: "a",
                                    chapters: [chapter("a", "a", 5)],
                                    pageMode: .spread)
        // boundaries.count <= 1 → the whole book is the clamp range.
        XCTAssertEqual(w.chapterSpreadRange(0).lo, 0)
        XCTAssertEqual(w.chapterSpreadRange(0).hi, 2)
    }

    func testChapterSpreadRangeCrossChapter() {
        // ch0: 3 imgs / ch1: 4 imgs, offset0 → 1 spacer before ch1.
        // spreads [[0,1],[2],[4,5],[6,7]] — ch0 owns spreads 0-1,
        // ch1 owns 2-3 (spreads never mix chapters).
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 4)],
                                    pageMode: .spread)
        let r0 = w.chapterSpreadRange(0)
        XCTAssertEqual(r0.lo, 0)
        XCTAssertEqual(r0.hi, 1)
        let r1 = w.chapterSpreadRange(1)
        XCTAssertEqual(r1.lo, 2)
        XCTAssertEqual(r1.hi, 3)
    }

    // MARK: - chapter-local slider (web syncChapterSlider parity)

    func testChapterSliderSingleChapterFullBook() {
        // Single chapter: the slider spans the whole book, as before.
        // spreads [[0,1],[2,3],[4]] → span 2.
        let w = ReaderWork.assemble(clickedPath: "a",
                                    chapters: [chapter("a", "a", 5)],
                                    pageMode: .spread)
        XCTAssertEqual(w.chapterSliderMax(at: 0), 2)
        XCTAssertEqual(w.idxToChapterSlider(0), 0)
        XCTAssertEqual(w.idxToChapterSlider(4), 2)
        XCTAssertEqual(w.chapterSliderToIdx(0, at: 0), 0)
        XCTAssertEqual(w.chapterSliderToIdx(1, at: 0), 2)
        XCTAssertEqual(w.chapterSliderToIdx(2, at: 0), 4)
    }

    func testChapterSliderCrossChapterScoped() {
        // ch0: 3 imgs / ch1: 4 imgs, offset0 → 1 spacer before ch1.
        // spreads [[0,1],[2],[4,5],[6,7]] — ch0 owns spreads 0-1,
        // ch1 owns 2-3 (boundaries [0,4]).
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 4)],
                                    pageMode: .spread)
        // ch0 side: span covers only its 2 spreads.
        XCTAssertEqual(w.chapterSliderMax(at: 2), 1)
        XCTAssertEqual(w.idxToChapterSlider(0), 0)
        XCTAssertEqual(w.idxToChapterSlider(2), 1)
        XCTAssertEqual(w.chapterSliderToIdx(0, at: 2), 0)
        XCTAssertEqual(w.chapterSliderToIdx(1, at: 2), 2)
        // ch1 side: global idx 5 → chapter1 local spread 0, idx 6 → 1.
        XCTAssertEqual(w.chapterSliderMax(at: 5), 1)
        XCTAssertEqual(w.idxToChapterSlider(5), 0)
        XCTAssertEqual(w.idxToChapterSlider(6), 1)
        XCTAssertEqual(w.chapterSliderToIdx(0, at: 5), 4)
        XCTAssertEqual(w.chapterSliderToIdx(1, at: 5), 6)
    }

    func testChapterSliderToIdxClampsToChapterNotBook() {
        // The whole point of the change: a slider value can never resolve
        // into a sibling chapter — overflow clamps to the chapter's own
        // hi, underflow to its own lo.
        let w = ReaderWork.assemble(clickedPath: "w/01",
                                    chapters: [chapter("01", "w/01", 3),
                                               chapter("02", "w/02", 4)],
                                    pageMode: .spread)
        // at ch0 (idx 2): val 99 → ch0's last spread first page (2),
        // never ch1's first page (4).
        XCTAssertEqual(w.chapterSliderToIdx(99, at: 2), 2)
        XCTAssertEqual(w.chapterSliderToIdx(-9, at: 5), 4)
        // idxToChapterSlider on a spacer global index stays in range.
        XCTAssertEqual(w.idxToChapterSlider(3), 0)
    }

    // MARK: - tap zones (test_viewer_tapmode: L/R modes + center chrome)

    func testZoneActionLeftMode() {
        XCTAssertEqual(zoneAction(frac: 0.10, tapForwardLeft: true), .turn(1))
        XCTAssertEqual(zoneAction(frac: 0.90, tapForwardLeft: true), .turn(-1))
    }

    func testZoneActionRightMode() {
        XCTAssertEqual(zoneAction(frac: 0.10, tapForwardLeft: false), .turn(-1))
        XCTAssertEqual(zoneAction(frac: 0.90, tapForwardLeft: false), .turn(1))
    }

    func testZoneActionCenterTogglesChrome() {
        XCTAssertEqual(zoneAction(frac: 0.50, tapForwardLeft: true), .toggleChrome)
        XCTAssertEqual(zoneAction(frac: 0.50, tapForwardLeft: false), .toggleChrome)
    }

    /// Boundary taps land on the declared 30%/70% edges — a tap exactly on
    /// the line goes to the outer side of the band it belongs to.
    func testZoneActionBoundaries() {
        XCTAssertEqual(zoneAction(frac: 0.29, tapForwardLeft: true), .turn(1))
        XCTAssertEqual(zoneAction(frac: 0.71, tapForwardLeft: true), .turn(-1))
        XCTAssertEqual(zoneAction(frac: 0.30, tapForwardLeft: true), .toggleChrome)
        XCTAssertEqual(zoneAction(frac: 0.70, tapForwardLeft: true), .toggleChrome)
    }

    // MARK: - page-turn commit rule

    func testCommitDirectionOnFlick() {
        // Predicted end ≥ half the viewport commits even on short travel.
        XCTAssertEqual(PageTurnMath.commitDirection(translation: 10,
                                                    predicted: 200,
                                                    viewWidth: 400), 1)
        XCTAssertEqual(PageTurnMath.commitDirection(translation: -10,
                                                    predicted: -200,
                                                    viewWidth: 400), -1)
    }

    func testCommitDirectionOnDistance() {
        // Deliberate drag past the web touchend threshold
        // `min(10% width, 70)` commits even without a flick.
        XCTAssertEqual(PageTurnMath.commitDirection(translation: 140,
                                                    predicted: 100,
                                                    viewWidth: 400), 1)
        XCTAssertEqual(PageTurnMath.commitDirection(translation: -140,
                                                    predicted: -100,
                                                    viewWidth: 400), -1)
        XCTAssertNil(PageTurnMath.commitDirection(translation: 30,
                                                  predicted: 30,
                                                  viewWidth: 400))
    }

    func testCommitDirectionThresholdMatchesWeb() {
        // web touchend: min(innerWidth * 0.10, 70) — 10% below 700pt,
        // capped at 70pt above it.
        XCTAssertEqual(PageTurnMath.commitDirection(translation: 40,
                                                    predicted: 0,
                                                    viewWidth: 400), 1)
        XCTAssertNil(PageTurnMath.commitDirection(translation: 39,
                                                  predicted: 0,
                                                  viewWidth: 400))
        XCTAssertEqual(PageTurnMath.commitDirection(translation: 70,
                                                    predicted: 0,
                                                    viewWidth: 800), 1)
        XCTAssertNil(PageTurnMath.commitDirection(translation: 69,
                                                  predicted: 0,
                                                  viewWidth: 800))
    }

    func testCommitDirectionRejectsZeroWidth() {
        XCTAssertNil(PageTurnMath.commitDirection(translation: 100,
                                                  predicted: 500,
                                                  viewWidth: 0))
    }

    // MARK: - landscape 1-page neighbour previews (#496)

    func testNeighborFramesTypicalPortraitPage() throws {
        // iPhone landscape ~852x393, AR 0.7 pages: each neighbour keeps
        // its own height-fit size and sits `gap` outside the centred
        // current page toward the screen edge.
        let size = CGSize(width: 852, height: 393)
        let frames = ReaderWork.neighborFrames(curAR: 0.7, prevAR: 0.7,
                                               nextAR: 0.7, in: size,
                                               gap: 10)
        let curW: CGFloat = 0.7 * 393   // 275.1 — height-fit, no width cap
        let nW: CGFloat = 0.7 * 393
        let curLeft = (852 - curW) / 2
        let curRight = curLeft + curW
        let prev = try XCTUnwrap(frames.prev)
        let next = try XCTUnwrap(frames.next)
        XCTAssertEqual(prev.minX, curRight + 10, accuracy: 0.001)
        XCTAssertEqual(prev.width, nW, accuracy: 0.001)
        XCTAssertEqual(prev.height, 393, accuracy: 0.001)
        // next's RIGHT edge is gap left of the current page's left edge.
        XCTAssertEqual(next.maxX, curLeft - 10, accuracy: 0.001)
        XCTAssertEqual(next.width, nW, accuracy: 0.001)
        // Both centred vertically like the pager cell.
        XCTAssertEqual(prev.midY, 393.0 / 2, accuracy: 0.001)
        XCTAssertEqual(next.midY, 393.0 / 2, accuracy: 0.001)
    }

    func testNeighborFramesWideNeighbourBleedsOffScreen() throws {
        // A wide neighbour (AR 1.4) is wider than its margin: it keeps
        // its own fit and bleeds past the screen edge — the display
        // clips it, matching the web strip's overflow behaviour.
        let size = CGSize(width: 852, height: 393)
        let frames = ReaderWork.neighborFrames(curAR: 0.7, prevAR: 1.4,
                                               nextAR: nil, in: size,
                                               gap: 10)
        let prev = try XCTUnwrap(frames.prev)
        XCTAssertNil(frames.next)
        // AR 1.4 height-fit: w = 1.4*393 = 550.2 — far past the ~288pt
        // margin, so prev.maxX lands well beyond the viewport width.
        XCTAssertEqual(prev.width, 1.4 * 393, accuracy: 0.001)
        XCTAssertGreaterThan(prev.maxX, size.width)
    }

    func testNeighborFramesNilARMeansNoPreview() {
        let size = CGSize(width: 852, height: 393)
        let frames = ReaderWork.neighborFrames(curAR: 0.7, prevAR: nil,
                                               nextAR: 0.7, in: size)
        XCTAssertNil(frames.prev)
        XCTAssertNotNil(frames.next)
    }
}
