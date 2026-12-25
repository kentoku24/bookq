import BookqCore
import XCTest
@testable import Bookq

final class ReaderPreheaterTests: XCTestCase {
    private let api = StubURLProtocol.api()

    func testOpenRequestsStartAtSavedTreePageAtFullQuality() {
        let node = TreeNode(name: "01", type: "folder", children: [
            TreeNode(name: "nested", type: "folder"),
            TreeNode(name: "p00.jpg", type: "image"),
            TreeNode(name: "p01.jpg", type: "image"),
            TreeNode(name: "p02.jpg", type: "image"),
            TreeNode(name: "p03.jpg", type: "image"),
        ])

        let requests = ReaderPreheater.openRequests(
            api: api, node: node, folder: "w/01",
            savedPage: 2, originalImages: false)

        XCTAssertEqual(
            requests.map { $0.url.path },
            ["/view/w/01/p02.jpg", "/view/w/01/p03.jpg"])
        XCTAssertTrue(requests.allSatisfy { $0.purpose == .pageFull })
        XCTAssertTrue(requests.allSatisfy { $0.variantWidth == nil })
    }

    func testOpenDecodesVisibleSpreadBeforeFartherCorridor() {
        let work = singleChapterWork(count: 12, mode: .spread)

        let plan = ReaderPreheater.plan(
            work: work, centerSpread: 1, direction: 0,
            settled: false, originalImages: false, api: api)

        XCTAssertEqual(
            Array(paths(plan.decode).prefix(2)),
            ["/view/w/01/p02.jpg", "/view/w/01/p03.jpg"])
        XCTAssertTrue(plan.decode.allSatisfy { $0.purpose == .pageFast })
        XCTAssertFalse(paths(plan.warm).contains("/view/w/01/p02.jpg"))
        XCTAssertFalse(paths(plan.warm).contains("/view/w/01/p03.jpg"))
        XCTAssertEqual(paths(plan.warm).first, "/view/w/01/p08.jpg")
    }

    func testForwardMotionPrioritizesForwardCorridor() throws {
        let work = singleChapterWork(count: 16, mode: .single)

        let plan = ReaderPreheater.plan(
            work: work, centerSpread: 4, direction: 1,
            settled: false, originalImages: false, api: api)

        let warm = paths(plan.warm)
        let forward = try XCTUnwrap(warm.firstIndex(of: "/view/w/01/p07.jpg"))
        let backward = try XCTUnwrap(warm.firstIndex(of: "/view/w/01/p03.jpg"))
        XCTAssertLessThan(forward, backward)
    }

    func testReverseDirectionUsesReverseCorridor() throws {
        let work = singleChapterWork(count: 16, mode: .single)

        let plan = ReaderPreheater.plan(
            work: work, centerSpread: 4, direction: -1,
            settled: false, originalImages: false, api: api)

        let warm = paths(plan.warm)
        let backward = try XCTUnwrap(warm.firstIndex(of: "/view/w/01/p01.jpg"))
        let forward = try XCTUnwrap(warm.firstIndex(of: "/view/w/01/p05.jpg"))
        XCTAssertLessThan(backward, forward)
    }

    func testSettledNearSpreadsDecodeFullAndFarCorridorWarmsBytes() {
        let work = singleChapterWork(count: 16, mode: .single)

        let plan = ReaderPreheater.plan(
            work: work, centerSpread: 4, direction: 1,
            settled: true, originalImages: false, api: api)

        XCTAssertEqual(paths(plan.decode).first, "/view/w/01/p04.jpg")
        XCTAssertTrue(paths(plan.decode).contains("/view/w/01/p05.jpg"))
        XCTAssertTrue(paths(plan.decode).contains("/view/w/01/p03.jpg"))
        XCTAssertTrue(plan.decode.allSatisfy { $0.purpose == .pageFull })
        XCTAssertTrue(plan.warm.allSatisfy { $0.purpose == .pageFull })
        XCTAssertFalse((plan.decode + plan.warm).contains {
            $0.url.absoluteString.contains("w=1600")
        })
    }

    func testOriginalImagesStillUseFastTierInMotionAndOriginalWhenSettled() throws {
        let work = singleChapterWork(count: 8, mode: .single)

        let motion = ReaderPreheater.plan(
            work: work, centerSpread: 2, direction: 1,
            settled: false, originalImages: true, api: api)
        let fast = try XCTUnwrap(motion.decode.first)
        XCTAssertEqual(fast.purpose, .pageFast)
        XCTAssertEqual(fast.variantWidth, PageTurnMath.fastPageWidth)
        XCTAssertTrue(fast.url.path.hasPrefix("/view/"))
        XCTAssertEqual(queryValue("w", in: fast.url), String(PageTurnMath.fastPageWidth))

        let settled = ReaderPreheater.plan(
            work: work, centerSpread: 2, direction: 1,
            settled: true, originalImages: true, api: api)
        let full = try XCTUnwrap(settled.decode.first)
        XCTAssertEqual(full.purpose, .pageFull)
        XCTAssertTrue(full.url.path.hasPrefix("/image/"))
        XCTAssertNil(queryValue("w", in: full.url))
    }

    func testSpacerPagesProduceNoImageRequests() {
        let work = crossChapterWork()

        let plan = ReaderPreheater.plan(
            work: work, centerSpread: 1, direction: 1,
            settled: true, originalImages: false, api: api)

        XCTAssertFalse((plan.decode + plan.warm).contains {
            $0.url.absoluteString.contains("__spacer__")
        })
        XCTAssertEqual(
            paths(plan.warm),
            ["/view/w/02/p02.jpg", "/view/w/02/p03.jpg"])
    }

    func testCrossChapterPagesUseTheirOwnFolderAndName() {
        let work = crossChapterWork()

        let plan = ReaderPreheater.plan(
            work: work, centerSpread: 1, direction: 1,
            settled: true, originalImages: false, api: api)

        XCTAssertEqual(
            Array(paths(plan.decode).prefix(3)),
            ["/view/w/01/p02.jpg", "/view/w/02/p00.jpg", "/view/w/02/p01.jpg"])
    }

    private func paths(_ requests: [ImageRequest]) -> [String] {
        requests.map(\.url.path)
    }

    private func queryValue(_ name: String, in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == name }?
            .value
    }

    private func singleChapterWork(count: Int, mode: ReaderPageMode) -> ReaderWork {
        let chapter = ReaderChapter(
            name: "01", fullPath: "w/01",
            images: pageRefs(folder: "w/01", count: count))
        return ReaderWork.assemble(
            clickedPath: "w/01", chapters: [chapter],
            pageMode: mode, spreadOffset: 0)
    }

    private func crossChapterWork() -> ReaderWork {
        ReaderWork.assemble(
            clickedPath: "w/01",
            chapters: [
                ReaderChapter(name: "01", fullPath: "w/01",
                              images: pageRefs(folder: "w/01", count: 3)),
                ReaderChapter(name: "02", fullPath: "w/02",
                              images: pageRefs(folder: "w/02", count: 4)),
            ],
            pageMode: .spread, spreadOffset: 0)
    }

    private func pageRefs(folder: String, count: Int) -> [PageRef] {
        (0..<count).map {
            PageRef(name: String(format: "p%02d.jpg", $0), folder: folder)
        }
    }
}
