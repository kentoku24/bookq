import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// Long strips where one volume leads into the next, and into the end face.
/// The screen is 402 x 874 pt unless a test says otherwise; a strip of
/// 400 x 6000 pixels is 6030 pt high there.
@MainActor
final class LongStripVolumesTests: XCTestCase {
    nonisolated private static let scope = "long-strip-volumes.test|anon"
    private static let phone = CGSize(width: 402, height: 874)
    private static let phoneOnItsSide = CGSize(width: 874, height: 402)
    private static let plain = CGSize(width: 80, height: 120)
    private static let strip = CGSize(width: 400, height: 6000)
    /// The steps down `strip` when nothing is known of its gutters.
    private static let steps: [CGFloat] = [743, 1486, 2229, 2972, 3715, 4457, 5156]

    private typealias Volume = (name: String, pages: [CGSize])

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var root: URL!
    private var opened: [(ReaderSession, ReaderPagerController)] = []
    /// What the library holds while a book is open.
    private var shelf: [Volume] = []
    private var time = ContinuousClock.now

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "LongStripVolumesTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LongStripVolumesTests-\(UUID().uuidString)", isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        // Unconfigured: pages stay empty frames, which is all layout needs.
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 8 * 1024 * 1024, aspectRatioFile: nil)
    }

    override func tearDown() async throws {
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Fixtures

    private static func name(_ page: Int) -> String { "p\(page).jpg" }

    private static func library(_ volumes: [Volume]) -> [TreeNode] {
        [TreeNode(name: "S", type: "folder", children: volumes.map { volume in
            // Of an archive no page sizes are asked for.
            TreeNode(name: volume.name, type: "folder", children: volume.pages.indices.map {
                TreeNode(name: Self.name($0), type: "image")
            }, archive: true)
        })]
    }

    /// The app has seen these pages before, so it knows their shapes.
    private func know(_ volume: Volume) {
        for (page, size) in volume.pages.enumerated() {
            pipeline.recordPixelSize(
                size, for: StubURLProtocol.api().pageURL(folder: "S/\(volume.name)",
                                                         name: Self.name(page), original: false),
                generation: pipeline.aspectRatioGeneration)
        }
    }

    /// Opens a volume of `shelf`.
    private func open(_ volume: String, on screen: CGSize = phone, known: Bool = true,
                      fromStart: Bool = false, facts: BookFactsStore? = nil) async throws
        -> (ReaderSession, ReaderPagerController) {
        if known { shelf.forEach(know) }
        let session = ReaderSession(
            path: "S/\(volume)",
            deps: .init(api: StubURLProtocol.api(), tree: Self.library(shelf), progress: progress,
                        offline: offline, originalImages: false, external: nil,
                        pipeline: pipeline, bookFacts: facts, stripDepths: depths,
                        readingOrder: { [unowned self] in ReadingOrder(for: $0, in: Self.library(shelf)) },
                        now: { [unowned self] in time }),
            prefs: prefs, startFromBeginning: fromStart)
        session.setDisplayScale(3)
        let controller = ReaderPagerController(session: session, onClose: {})
        opened.append((session, controller))
        controller.loadViewIfNeeded()
        await session.load(viewport: screen)
        XCTAssertEqual(session.loadState, .ready)
        controller.view.frame = CGRect(origin: .zero, size: screen)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (session, controller)
    }

    private var depths: StripDepthStore {
        StripDepthStore(defaults: defaults, scope: "unit.test|a@b")
    }

    /// Where the reader is: volume, page and, on a strip, the offset. The
    /// engine and the session must agree on it.
    private func place(_ session: ReaderSession, _ controller: ReaderPagerController,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        let offset = controller.currentStripView?.offset
        XCTAssertEqual(offset, session.strips.offset(ofPage: session.currentIdx), file: file, line: line)
        let place = [session.chapterTitle, session.counterText].compactMap { $0 }
        return (place + [offset.map { "at \(Int($0))" }].compactMap { $0 }).joined(separator: " ")
    }

    /// A swipe onward, from `spread` of the pager, let go after 40% of the
    /// way.
    private func swipeOnward(_ controller: ReaderPagerController) throws {
        let pager = controller.pagerScrollView
        let start = pager.contentOffset
        controller.scrollViewWillBeginDragging(pager)
        var landing = start
        try steer(pager.panGestureRecognizer, at: .zero, velocity: .zero,
                  translation: CGPoint(x: 0.4 * pager.bounds.width, y: 0)) {
            controller.scrollViewWillEndDragging(pager, withVelocity: .zero,
                                                 targetContentOffset: &landing)
        }
        XCTAssertEqual(landing, start)
        controller.scrollViewDidEndDragging(pager, willDecelerate: false)
    }

    // MARK: - From volume to volume

    /// Down the last page of a volume, into the next one's first at its top,
    /// and back to where the last step was.
    func testAVolumeEndsWithTheLastStepOfItsLongPage() async throws {
        shelf = [("a", [Self.plain, Self.strip]), ("b", [Self.strip, Self.plain])]
        let (session, controller) = try await open("a")
        func turn(_ intent: TapIntent) -> String {
            session.turn(intent)
            return place(session, controller)
        }
        XCTAssertEqual(turn(.next), "a 2 / 2 at 0")
        for stop in Self.steps { XCTAssertEqual(turn(.next), "a 2 / 2 at \(Int(stop))") }
        XCTAssertEqual(session.chapterBanner, nil)
        XCTAssertEqual(turn(.next), "b 1 / 2 at 0")
        XCTAssertEqual(session.chapterBanner, "b")
        XCTAssertEqual(progress.entries["S/a"]?.isFinished, true)
        XCTAssertEqual(turn(.previous), "a 2 / 2 at 5156")
        XCTAssertEqual(turn(.previous), "a 2 / 2 at 4457")
        XCTAssertEqual(turn(.next), "a 2 / 2 at 5156")
        XCTAssertEqual(turn(.next), "b 1 / 2 at 0")
        XCTAssertEqual(turn(.next), "b 1 / 2 at 743")
        // The volume keys and the page list lead to the top.
        session.goToPreviousChapter()
        session.goTo(page: 1, animated: false)
        XCTAssertEqual(place(session, controller), "a 2 / 2 at 0")
        session.goToNextChapter()
        XCTAssertEqual(place(session, controller), "b 1 / 2 at 0")
    }

    /// The end face comes after the last step, and a sideways swipe leads to
    /// it from anywhere on the page. From there the reader comes back to the
    /// last step.
    func testTheEndFaceComesAfterTheLastStep() async throws {
        shelf = [("a", [Self.plain]), ("b", [Self.plain, Self.strip])]
        let (session, controller) = try await open("b")
        session.turn(.next)
        for stop in Self.steps {
            session.turn(.next)
            XCTAssertEqual(place(session, controller), "b 2 / 2 at \(Int(stop))")
            XCTAssertFalse(session.endReached)
        }
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        XCTAssertEqual(place(session, controller), "b 2 / 2 at 5156")
        session.turn(.previous)
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(place(session, controller), "b 2 / 2 at 5156")

        while controller.currentStripView!.offset > 1486 { session.turn(.previous) }
        XCTAssertEqual(place(session, controller), "b 2 / 2 at 1486")
        try swipeOnward(controller)
        let isEnd = await eventually { session.endReached }
        XCTAssertTrue(isEnd, place(session, controller))
        XCTAssertEqual(place(session, controller), "b 2 / 2 at 1486", "the swipe went down the page")
        session.turn(.previous)
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(place(session, controller), "b 2 / 2 at 5156")
        session.close()
        XCTAssertEqual(try XCTUnwrap(depths.depth(leaf: "S/b", page: Self.name(1))), 5156.0 / 6030,
                       accuracy: 1e-6)
    }

    /// The swipe leads on into a volume that has come meanwhile, too.
    func testASwipeFromTheMiddleOfALongPageLeadsIntoTheNextVolume() async throws {
        shelf = [("a", [Self.strip])]
        let (session, controller) = try await open("a")
        session.turn(.next)
        XCTAssertEqual(place(session, controller), "1 / 1 at 743")
        shelf.append(("b", [Self.plain]))
        try swipeOnward(controller)
        let isThere = await eventually { session.chapterTitle == "b" }
        XCTAssertTrue(isThere, place(session, controller))
        XCTAssertFalse(session.endReached)
        session.turn(.previous)
        XCTAssertEqual(place(session, controller), "a 1 / 1 at 5156")
    }

    /// One of the last two pages turns out to be a long strip while the end
    /// face is up.
    func testTheEndFaceLeadsBackToALongPageFoundMeanwhile() async throws {
        shelf = [("a", [Self.plain, Self.plain, Self.plain, Self.strip])]
        let (session, controller) = try await open("a", on: Self.phoneOnItsSide, known: false)
        session.turn(.next)
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        session.pageDidLoad(3, aspectRatio: 400.0 / 6000)
        let isFound = await eventually { session.work?.spreads == [[0], [1, 2], [3]] }
        XCTAssertTrue(isFound)
        XCTAssertTrue(session.endReached)
        session.turn(.previous)
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(place(session, controller), "4 / 4 at 6798")
    }

    /// Home and End, with the end face up as well; and a volume that is read
    /// from its start again does not open where this device left it.
    func testHomeEndAndReadingFromTheStart() async throws {
        shelf = [("a", [Self.plain, Self.strip]), ("b", [Self.strip, Self.plain, Self.strip])]
        let (session, controller) = try await open("b")
        session.turn(.next)
        session.goToChapterEnd()
        XCTAssertEqual(place(session, controller), "b 3 / 3 at 5156")
        session.goToChapterStart()
        XCTAssertEqual(place(session, controller), "b 1 / 3 at 0")
        session.goToChapterEnd()
        for (key, place) in [("Home", "b 1 / 3 at 0"), ("End", "b 3 / 3 at 5156")] {
            session.goToChapterEnd()
            session.turn(.previous)
            session.turn(.next, pastStrip: true)
            XCTAssertTrue(session.endReached, key)
            if key == "Home" { session.goToChapterStart() } else { session.goToChapterEnd() }
            XCTAssertFalse(session.endReached, key)
            XCTAssertEqual(self.place(session, controller), place, key)
        }
        session.close()

        progress.record(path: "S/b", page: 0, total: 3)
        depths.keep(0.5, leaf: "S/b", page: Self.name(0))
        depths.keep(0.5, leaf: "S/a", page: Self.name(1))
        let (resumed, itsController) = try await open("b")
        XCTAssertEqual(place(resumed, itsController), "b 1 / 3 at 3015")
        resumed.close()
        let (again, controllerAgain) = try await open("b", fromStart: true)
        XCTAssertEqual(place(again, controllerAgain), "b 1 / 3 at 0")
        again.turn(.previous)
        XCTAssertEqual(place(again, controllerAgain), "a 2 / 2 at 5156")
    }

    // MARK: - What is saved

    /// Going down a long page is no turn: a volume that was only looked into
    /// stays unread, however far down.
    func testStepsDoNotMakeALookARead() async throws {
        shelf = [("a", [Self.plain]), ("b", [Self.strip, Self.plain]), ("c", [Self.plain])]
        let looks: [(String, (ReaderSession) -> Void)] = [
            ("and up again", { for _ in 1...3 { $0.turn(.previous) } }),
            ("a swipe back", {
                $0.engineWillBeginDragging()
                $0.engineDidChangeSpread(0, userInitiated: true)
                $0.engineDidSettle(on: 0)
            }),
        ]
        for (what, comeBack) in looks {
            let (session, controller) = try await open("a")
            session.turn(.next)
            for _ in 1...2 { session.turn(.next) }
            XCTAssertEqual(place(session, controller), "b 1 / 2 at 1486", what)
            comeBack(session)
            XCTAssertEqual(session.chapterTitle, "a", what)
            XCTAssertNil(progress.entries["S/b"], what)
            session.close()
            XCTAssertNil(progress.entries["S/b"], what)
            XCTAssertEqual(progress.lastRead?.path, "S/a", what)
        }

        // Nor does it hold up who passes by.
        let (passing, _) = try await open("a")
        passing.goToNextChapter()
        passing.turn(.next)
        passing.goToNextChapter()
        XCTAssertEqual(passing.chapterTitle, "c")
        XCTAssertNil(progress.entries["S/b"])
        passing.close()

        // Who has stayed is saved once, whatever comes after.
        let (staying, _) = try await open("a")
        staying.turn(.next)
        staying.flush()
        let saved = try XCTUnwrap(progress.entries["S/b"])
        progress.nowMs = { saved.ts + 1000 }
        for _ in 1...3 { staying.turn(.next) }
        staying.flush()
        XCTAssertEqual(progress.entries["S/b"], saved)
        staying.close()
        XCTAssertEqual(progress.entries["S/b"], saved)
    }

    /// How deep a long page was read is kept with the position, for the same
    /// volumes: one only looked into or passed by opens where it was left.
    func testTheDepthIsKeptOfVolumesThatWereRead() async throws {
        shelf = [("a", [Self.plain, Self.strip, Self.plain]), ("b", [Self.strip, Self.plain]),
                 ("c", [Self.plain])]
        func note(_ volume: String, _ page: Int) -> Int? {
            depths.depth(leaf: "S/\(volume)", page: Self.name(page)).map { Int(($0 * 6030).rounded()) }
        }
        let ways: [(String, (ReaderSession) -> Void)] = [
            ("a tap back", { $0.turn(.previous) }),
            ("down and up again", { session in
                for _ in 1...2 { session.turn(.next) }
                for _ in 1...3 { session.turn(.previous) }
            }),
            ("a swipe back from further down", { session in
                session.turn(.next)
                session.engineWillBeginDragging()
                session.flush()
                session.engineDidChangeSpread(2, userInitiated: true)
                session.flush()
                session.engineDidSettle(on: 2)
            }),
            ("past it", { $0.goToNextChapter() }),
        ]
        for (what, leave) in ways {
            progress.mergeRemote(path: "S/b", page: 0, total: 2, ts: 1000)
            depths.keep(0.5, leaf: "S/b", page: Self.name(0))
            let (session, _) = try await open("a")
            if what == "past it" {
                session.goToNextChapter()
            } else {
                session.goToChapterEnd()
                session.turn(.next)
            }
            XCTAssertEqual(session.chapterTitle, "b", what)
            leave(session)
            XCTAssertNotEqual(session.chapterTitle, "b", what)
            session.close()
            XCTAssertEqual(progress.entries["S/b"]?.ts, 1000, what)
            XCTAssertEqual(note("b", 0), 3015, what)
        }

        // Under a finger that has the strip a page on, still the page it took
        // hold of.
        let (dragged, _) = try await open("a", fromStart: true)
        for _ in 1...3 { dragged.turn(.next) }
        XCTAssertEqual(note("a", 1), 1486)
        let held = SlidingEngine()
        held.isStripHeld = true
        dragged.engine = held
        dragged.engineWillBeginDragging()
        dragged.engineDidChangeSpread(2, userInitiated: true)
        dragged.flush()
        XCTAssertEqual(progress.entries["S/a"]?.page, 1)
        XCTAssertEqual(note("a", 1), 1486)
        dragged.engineDidSettle(on: 2)
        XCTAssertNil(note("a", 1))
        dragged.close()

        // Left from its middle by a swipe, a volume opens there again.
        shelf[0].pages = [Self.plain, Self.strip]
        let (session, _) = try await open("a", fromStart: true)
        for _ in 1...3 { session.turn(.next) }
        session.turn(.next, pastStrip: true)
        XCTAssertEqual(session.chapterTitle, "b")
        XCTAssertEqual(progress.entries["S/a"]?.page, 1)
        XCTAssertEqual(note("a", 1), 1486)
        // The volume come to is noted when it is saved, and from then on at
        // every step.
        session.turn(.next)
        XCTAssertEqual(note("b", 0), 3015)
        session.flush()
        XCTAssertEqual(note("b", 0), 743)
        session.turn(.next)
        XCTAssertEqual(note("b", 0), 1486)
        session.turn(.next, pastStrip: true)
        XCTAssertNil(note("b", 0), "the note is of a page left since")
        session.close()

        // Saved while a finger has the strip two pages on.
        shelf[1].pages = [Self.strip]
        shelf[2].pages = [Self.plain, Self.plain]
        let (far, _) = try await open("a")
        far.turn(.next, pastStrip: true)
        far.turn(.next)
        XCTAssertEqual(far.chapterTitle, "b")
        far.engine = held
        far.engineWillBeginDragging()
        for spread in [3, 4] { far.engineDidChangeSpread(spread, userInitiated: true) }
        XCTAssertEqual(far.counterText, "2 / 2")
        far.flush()
        XCTAssertTrue(far.engine === held)
        XCTAssertEqual(progress.lastRead?.path, "S/b")
        XCTAssertEqual(note("b", 0), 743)
        far.close()
    }

    /// One finger after the other, each before the strip has landed: the
    /// volume in between was read, and is left at the end it was turned from.
    func testTheDepthOfAVolumeFlickedThrough() async throws {
        shelf = [("a", [Self.plain]), ("b", [Self.strip]), ("c", [Self.plain])]
        let height = 6030.0
        for (from, to, spreads, depth) in [("a", "c", [1, 2], nil), ("c", "a", [1, 0], 5156 / height)] {
            depths.keep(0.5, leaf: "S/b", page: Self.name(0))
            let (session, _) = try await open(from)
            for spread in spreads {
                session.engineWillBeginDragging()
                session.engineDidChangeSpread(spread, userInitiated: true)
            }
            session.engineDidSettle(on: spreads[1])
            XCTAssertEqual(session.chapterTitle, to)
            XCTAssertEqual(progress.entries["S/b"]?.isFinished, true)
            let kept = depths.depth(leaf: "S/b", page: Self.name(0))
            XCTAssertEqual(kept ?? 0, depth ?? 0, accuracy: 1e-6, "\(from) to \(to)")
            session.close()

            // The second finger comes back: the page is as it was caught.
            let (caught, _) = try await open(from)
            for spread in spreads {
                caught.engineWillBeginDragging()
                caught.engineDidChangeSpread(spread, userInitiated: true)
            }
            caught.engineDidChangeSpread(1, userInitiated: true)
            caught.engineDidSettle(on: 1)
            XCTAssertEqual(caught.chapterTitle, "b")
            XCTAssertEqual(caught.strips.depth ?? 0, depth ?? 0, accuracy: 1e-6, "\(from) and back")
            caught.close()
        }
    }

    private final class SlidingEngine: ReaderEngine {
        var isMoving = false
        var isStripHeld = false
        var reloads: [Int] = []
        func reloadLayout(scrollTo spread: Int) { reloads.append(spread) }
        func scroll(to spread: Int, animated: Bool) {}
        func resetZoom(animated: Bool) {}
        func pageGeometryChanged() {}
    }

    /// The spreads get other numbers when a page turns out to be a long
    /// strip. That is no turn, and what the reader has done before still
    /// counts for the pages it was done on.
    func testNewSpreadNumbersChangeNothingThatIsSaved() async throws {
        shelf = [("a", Array(repeating: Self.plain, count: 4)),
                 ("b", Array(repeating: Self.plain, count: 4)), ("c", [Self.plain, Self.plain])]
        progress.mergeRemote(path: "S/b", page: 0, total: 4, ts: 1000)
        progress.mergeRemote(path: "S/a", page: 2, total: 4, ts: 2000)
        func assertUnread(_ what: String, line: UInt = #line) {
            XCTAssertEqual(progress.entries["S/b"]?.page, 0, what, line: line)
            XCTAssertEqual(progress.entries["S/b"]?.ts, 1000, what, line: line)
        }
        let found = [[0], [1, 2], [3], [4, 5], [6, 7], [8, 9]]

        // While the reader looks into the next volume.
        for hasFound in [false, true] {
            let (session, _) = try await open("a", on: Self.phoneOnItsSide, known: false)
            XCTAssertEqual(session.work?.spreads, [[0, 1], [2, 3], [4, 5], [6, 7], [8, 9]])
            session.turn(.next)
            XCTAssertEqual(session.currentSpread, 2)
            if hasFound {
                session.pageDidLoad(0, aspectRatio: 400.0 / 6000)
                let isRegrouped = await eventually { session.work?.spreads == found }
                XCTAssertTrue(isRegrouped)
                XCTAssertEqual(session.currentSpread, 3)
            }
            XCTAssertEqual(session.currentIdx, 4)
            session.turn(.previous)
            session.close()
            assertUnread("found: \(hasFound)")
            XCTAssertEqual(progress.lastRead?.path, "S/a")
        }

        // The reader lies still: nothing has been read.
        let (still, _) = try await open("b", on: Self.phoneOnItsSide, known: false)
        still.pageDidLoad(0, aspectRatio: 400.0 / 6000)
        let isRegrouped = await eventually { still.work?.spreads == found }
        XCTAssertTrue(isRegrouped)
        still.flush()
        still.close()
        assertUnread("still")

        // While a swipe slides: that turn is made first.
        progress.record(path: "S/a", page: 1, total: 4)
        let (sliding, _) = try await open("a", on: Self.phoneOnItsSide, known: false)
        sliding.turn(.next)
        XCTAssertEqual(sliding.currentIdx, 2)
        let engine = SlidingEngine()
        sliding.engine = engine
        engine.isMoving = true
        sliding.engineWillBeginDragging()
        sliding.engineDidChangeSpread(2, userInitiated: true)
        sliding.pageDidLoad(0, aspectRatio: 400.0 / 6000)
        await settle(0.1)
        XCTAssertEqual(sliding.currentSpread, 2)
        assertUnread("sliding")
        engine.isMoving = false
        // All within one millisecond.
        let ms = progress.nowMs() + 1000
        progress.nowMs = { ms }
        sliding.engineDidSettle(on: 2)
        XCTAssertEqual(sliding.work?.spreads, found)
        XCTAssertEqual(sliding.currentSpread, 3)
        XCTAssertEqual(engine.reloads, [3])
        XCTAssertEqual(progress.entries["S/a"]?.page, 2, "the page it was left at")
        XCTAssertEqual(progress.entries["S/a"]?.isFinished, true)
        assertUnread("landed")
        // On in the next volume, which is read by now.
        sliding.engineWillBeginDragging()
        sliding.engineDidChangeSpread(4, userInitiated: true)
        sliding.engineDidSettle(on: 4)
        sliding.close()
        XCTAssertEqual(progress.entries["S/b"]?.page, 2)
        XCTAssertEqual(progress.lastRead?.path, "S/b")
    }

    // MARK: - Volumes that came meanwhile

    /// The long pages of a volume that was not there when the book was
    /// opened, all of whose pages come after those it had.
    func testLongPagesOfAVolumeThatCameMeanwhile() async throws {
        for screen in [Self.phone, Self.phoneOnItsSide] {
            let last = screen == Self.phone ? 5156 : 6798
            shelf = [("a", [Self.strip, Self.plain])]
            let (session, controller) = try await open("a", on: screen)
            XCTAssertEqual(session.work?.longStrips, [0])
            session.goToChapterEnd()
            XCTAssertEqual(place(session, controller), "2 / 2")
            let volume = ("b", [Self.strip, Self.plain, Self.strip])
            shelf.append(volume)
            know(volume)
            session.turn(.next)
            XCTAssertEqual(place(session, controller), "b 1 / 3 at 0")
            let first = session.currentIdx
            XCTAssertEqual(session.work?.longStrips, [0, first, first + 2])
            XCTAssertEqual(session.work?.spreads.suffix(3), [[first], [first + 1], [first + 2]])
            session.turn(.next)
            let step = try XCTUnwrap(controller.currentStripView?.offset)
            XCTAssertGreaterThan(step, 0)
            session.turn(.previous)
            session.turn(.previous)
            XCTAssertEqual(place(session, controller), "a 2 / 2")
            session.turn(.previous)
            XCTAssertEqual(place(session, controller), "a 1 / 2 at \(last)")
            session.goToNextChapter()
            session.goToChapterEnd()
            XCTAssertEqual(place(session, controller), "b 3 / 3 at \(last)")
            session.goToChapterStart()
            session.turn(.next)
            session.close()

            let depth = try XCTUnwrap(depths.depth(leaf: "S/b", page: Self.name(0)))
            XCTAssertEqual(depth, Double(step / session.strips.layout(ofPage: first)!.height), accuracy: 1e-6)
            let (again, itsController) = try await open("b", on: screen)
            XCTAssertEqual(place(again, itsController), "b 1 / 3 at \(Int(step))")
            again.close()
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    /// A long first page is one already as the turn to it sets out.
    func testALongPageSlidesInAsOne() async throws {
        shelf = [("a", [Self.plain])]
        let (session, _) = try await open("a")
        let volume = ("b", [Self.strip, Self.plain])
        shelf.append(volume)
        know(volume)
        let sliding = SlidingEngine()
        sliding.isMoving = true
        session.engine = sliding
        session.turn(.next)
        XCTAssertTrue(session.engine === sliding)
        XCTAssertEqual(session.chapterTitle, "b")
        XCTAssertEqual(session.work?.longStrips, [session.currentIdx])
    }

    /// Another paper has the pages drawn anew. Nobody has read or moved for
    /// that, wherever the reader is and whatever a finger is doing.
    func testAnotherPaperMovesNothing() async throws {
        shelf = [("a", [Self.plain, Self.strip]), ("b", [Self.plain, Self.plain])]
        progress.mergeRemote(path: "S/b", page: 1, total: 2, ts: 1000)
        prefs.paper = .white
        let (session, controller) = try await open("a")
        func changePaper(_ what: String, line: UInt = #line) {
            func now() -> [String] {
                ["\(session.currentIdx)", "\(session.currentSpread)", "\(session.endReached)",
                 "\(session.chromeVisible)", "\(session.strips.depth as Any)"]
                    + progress.entries.sorted { $0.key < $1.key }.map { "\($0)" }
            }
            let before = now(), tone = session.tone
            session.setPaper(session.prefs.paper == .night ? .white : .night)
            controller.view.layoutIfNeeded()
            XCTAssertNotEqual(session.tone, tone, what, line: line)
            XCTAssertEqual(now(), before, what, line: line)
        }
        changePaper("on a page")
        session.goToChapterEnd()
        _ = session.stepInStrip(.previous)
        changePaper("down a long page")
        XCTAssertEqual(place(session, controller), "a 2 / 2 at 4457")

        let pager = controller.pagerScrollView
        let start = pager.contentOffset
        try pretend(pager, dragging: true) {
            controller.scrollViewWillBeginDragging(pager)
            pager.contentOffset.x -= 0.6 * pager.bounds.width
            XCTAssertEqual(session.chapterTitle, "b")
            changePaper("under a finger")
            session.flush()
            XCTAssertEqual(progress.entries["S/a"]?.page, 1)
            XCTAssertEqual(progress.entries["S/b"]?.ts, 1000)
            pager.contentOffset = start
        }
        controller.scrollViewDidEndDragging(pager, willDecelerate: false)
        XCTAssertEqual(place(session, controller), "a 2 / 2 at 4457")

        session.turn(.next, pastStrip: true)
        XCTAssertEqual(session.chapterTitle, "b")
        changePaper("on a look into the next volume")
        session.turn(.previous)
        XCTAssertEqual(session.chapterTitle, "a")
        XCTAssertEqual(progress.entries["S/b"]?.page, 1)
        XCTAssertEqual(progress.entries["S/b"]?.ts, 1000)

        for _ in 1...3 { session.turn(.next, pastStrip: true) }
        XCTAssertTrue(session.endReached)
        changePaper("under the end face")
        session.turn(.previous)
        XCTAssertEqual(place(session, controller), "b 2 / 2")
    }

    /// Nothing but the server's answer says that its first page is one, and
    /// where that one's gutters are.
    func testTheFactsOfAVolumeThatCameMeanwhile() async throws {
        func book(_ name: String) -> [String: Any] {
            ["path": "S/\(name)", "label": name, "kind": "volume", "pages": 2, "cover": "",
             "v": "", "added": 1]
        }
        let works = StubURLProtocol.json(["works": [
            ["id": "S", "title": "S", "books": [book("a"), book("b")]] as [String: Any]]])
        StubURLProtocol.handler = { @Sendable request in
            switch request.url?.path {
            case "/api/v1/works": return works
            case "/api/v1/book":
                let isB = request.url?.query?.contains("b") == true
                let path = isB ? "S/b" : "S/a"
                let cuts = (0..<10).map { Double(580 + $0 * 600) / 6000 }
                return StubURLProtocol.json([
                    "path": path, "complete": true,
                    "parts": [["path": path, "title": path, "pages": 2] as [String: Any]],
                    "pages": (0..<2).map { page in
                        let isStrip = isB && page == 0
                        return ["n": "p\(page).jpg", "v": "1", "w": isStrip ? 400 : 80,
                                "h": isStrip ? 6000 : 120, "cuts": isStrip ? cuts : []] as [String: Any]
                    }] as [String: Any])
            default: return StubURLProtocol.json([:], status: 404)
            }
        }
        let api = StubURLProtocol.api()
        let facts = BookFactsStore(apiProvider: { api }, scopeProvider: { "unit.test|a@b" },
                                   root: root.appendingPathComponent("facts"))
        shelf = [("a", [Self.plain, Self.plain])]
        let (session, controller) = try await open("a", known: false, facts: facts)
        session.goToChapterEnd()
        shelf.append(("b", [Self.strip, Self.plain]))
        XCTAssertNil(facts.facts(for: "S/b"))
        session.turn(.next)
        XCTAssertEqual(session.chapterTitle, "b")
        let isFound = await eventually { controller.currentStripView != nil }
        XCTAssertTrue(isFound, "nothing is known of the volume's pages")
        XCTAssertEqual(place(session, controller), "b 1 / 2 at 0")
        session.turn(.next)
        session.turn(.next)
        XCTAssertEqual(place(session, controller), "b 1 / 2 at 1050", "the gutters")
        XCTAssertEqual(session.aspectRatio(ofPage: session.currentIdx), 400.0 / 6000, accuracy: 1e-6)
    }

    // MARK: - Taps

    private func finger(_ x: CGFloat, y: CGFloat = 400) -> HandTouch {
        HandTouch(CGPoint(x: Self.phone.width * x, y: y))
    }

    private func land(_ finger: HandTouch, on recognizer: FingerTapRecognizer,
                      beside others: HandTouch..., buttons: UIEvent.ButtonMask = []) {
        recognizer.touchesBegan([finger], with: HandEvent(Set(others + [finger]), buttons: buttons))
    }

    private func lift(_ finger: HandTouch, from recognizer: FingerTapRecognizer,
                      beside others: HandTouch..., buttons: UIEvent.ButtonMask = []) {
        (finger.time, finger.now) = (0.05, .ended)
        recognizer.touchesEnded([finger], with: HandEvent(Set(others + [finger]), buttons: buttons))
    }

    /// A tap that stops the last page on its way does nothing else, and what
    /// is left of that way does not take the end face off.
    func testATapThatStopsTheLastPageDoesNotEndTheBook() async throws {
        shelf = [("a", [Self.strip])]
        let (session, controller) = try await open("a")
        let view = try XCTUnwrap(controller.currentStripView)
        let taps = controller.tapRecognizer
        while session.stepInStrip(.next) {}
        view.isGliding = { true }
        view.scrollViewDidEndDragging(view.scrollView, willDecelerate: true)
        let stopping = finger(0.15, y: 380), next = finger(0.15, y: 460)
        land(stopping, on: taps)
        lift(stopping, from: taps)
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(place(session, controller), "1 / 1 at 5156")

        view.scrollViewDidEndDragging(view.scrollView, willDecelerate: true)
        land(stopping, on: taps)
        land(next, on: taps, beside: stopping)
        lift(next, from: taps, beside: stopping)
        XCTAssertTrue(session.endReached, "the thumb beside it taps")
        lift(stopping, from: taps)
        XCTAssertTrue(session.endReached)

        // The same after a fling, should a key have brought the face.
        view.isGliding = { false }
        _ = view.fingerLands()
        var landing = CGPoint(x: 0, y: view.offset)
        view.scrollViewWillEndDragging(view.scrollView, withVelocity: .zero, targetContentOffset: &landing)
        XCTAssertTrue(view.isDrag)
        session.toggleChrome()
        view.delegate?.longStripMoved(view)
        view.delegate?.longStripRested(view)
        XCTAssertTrue(session.endReached)
        XCTAssertTrue(session.chromeVisible)
        XCTAssertEqual(place(session, controller), "1 / 1 at 5156")
    }

    /// The way back leads to the last step of a page that still glides under
    /// the end face, and Home to its top.
    func testAPageThatGlidesUnderTheEndFaceIsStopped() async throws {
        let ways: [(String, @MainActor (ReaderSession) -> Void, String)] = [
            ("back", { $0.turn(.previous) }, "2 / 2 at 5156"),
            ("End", { $0.goToChapterEnd() }, "2 / 2 at 5156"),
            ("Home", { $0.goToChapterStart() }, "1 / 2"),
        ]
        shelf = [("a", [Self.plain, Self.strip])]
        for (name, key, end) in ways {
            let (session, controller) = try await open("a")
            session.goToChapterEnd()
            _ = session.stepInStrip(.previous)
            let view = try XCTUnwrap(controller.currentStripView)
            try swipeOnward(controller)
            let isUp = await eventually { session.endReached }
            XCTAssertTrue(isUp, name)
            XCTAssertEqual(place(session, controller), "2 / 2 at 4457", name)
            var stops: [CGFloat] = []
            let stop: @convention(block) (AnyObject, CGPoint, Bool) -> Void = { _, place, _ in
                stops.append(place.y)
            }
            try pretend(view.scrollView, [(#selector(UIScrollView.setContentOffset(_:animated:)), stop)]) {
                try pretend(view.scrollView, decelerating: true) { key(session) }
            }
            XCTAssertFalse(session.endReached, name)
            XCTAssertEqual(place(session, controller), end, name)
            if session.currentIdx == 1 { XCTAssertFalse(stops.isEmpty, "\(name): it was not stopped") }
            session.close()
        }
    }

    private func view(_ identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        return root.subviews.lazy.compactMap { self.view(identifier, in: $0) }.first
    }

    /// Two thumbs in turn, each landing before the other lifts, go on under
    /// the end face. Not one of their taps may be missed: it would look like
    /// the pause after which a turn leads back to the shelf.
    func testDrummingThumbsStayOnTheEndFace() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        shelf = [("a", [Self.plain, Self.strip])]
        let (session, controller) = try await open("a")
        session.goToChapterEnd()
        let pager = controller.tapRecognizer
        let early = finger(0.15, y: 380), tapping = finger(0.15, y: 460)
        land(early, on: pager)
        land(tapping, on: pager, beside: early)
        lift(tapping, from: pager, beside: early)
        XCTAssertTrue(session.endReached)

        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ReaderEndLayer(session: session))
        window.isHidden = false
        defer { window.isHidden = true }
        let isUp = await eventually { self.view("readerEndFace", in: window)?.bounds.width ?? 0 > 0 }
        XCTAssertTrue(isUp)
        let element = try XCTUnwrap(view("readerEndFace", in: window))
        let face = try XCTUnwrap(element.gestureRecognizers?.lazy.compactMap { $0 as? FingerTapRecognizer }.first)
        let pan = try XCTUnwrap(element.gestureRecognizers?.lazy.compactMap { $0 as? UIPanGestureRecognizer }.first)
        XCTAssertTrue(element.isUserInteractionEnabled)

        // The one that was down before the face came.
        time += .seconds(0.4)
        lift(early, from: pager)
        time += .seconds(0.4)
        func thumb(_ n: Int) -> HandTouch { finger(0.15, y: n.isMultiple(of: 2) ? 380 : 460) }
        var down = thumb(0)
        land(down, on: face)
        for n in 1...8 {
            let next = thumb(n)
            land(next, on: face, beside: down)
            lift(down, from: face, beside: next)
            XCTAssertTrue(session.endReached, "\(n)")
            XCTAssertFalse(session.wantsToClose, "\(n)")
            time += .seconds(0.3)
            down = next
        }
        lift(down, from: face)
        XCTAssertFalse(session.wantsToClose)

        time += .seconds(1)
        let click = finger(0.15)
        land(click, on: face, buttons: .secondary)
        lift(click, from: face, buttons: .secondary)
        XCTAssertFalse(session.wantsToClose, "a secondary click")
        let flicking = finger(0.15)
        try steer(pan, at: flicking.point, velocity: CGPoint(x: 600, y: 0)) {
            land(flicking, on: face)
            lift(flicking, from: face)
        }
        XCTAssertFalse(session.wantsToClose, "a flick is no tap")
        // The thumb stays, and only the other finger moves.
        let pinch = try XCTUnwrap(element.gestureRecognizers?.lazy.compactMap { $0 as? UIPinchGestureRecognizer }.first)
        let staying = finger(0.15), moving = finger(0.6)
        land(staying, on: face)
        land(moving, on: face, beside: staying)
        moving.point.x -= 60
        let began: @convention(block) (AnyObject) -> Int = { _ in UIGestureRecognizer.State.began.rawValue }
        try pretend(pinch, [(#selector(getter: UIGestureRecognizer.state), began)]) {
            _ = element.perform(NSSelectorFromString("pinched:"), with: pinch)
        }
        lift(moving, from: face, beside: staying)
        lift(staying, from: face)
        XCTAssertFalse(session.wantsToClose, "a finger of a pinch")
        XCTAssertTrue(session.endReached)
        let middle = HandTouch(CGPoint(x: element.bounds.midX, y: 400))
        let hadChrome = session.chromeVisible
        land(middle, on: face)
        lift(middle, from: face)
        XCTAssertEqual(session.chromeVisible, !hadChrome)
        // Nothing moves with a thumb that slips: it has tapped.
        let last = finger(0.15)
        land(last, on: face)
        last.point.x += 17
        try steer(pan, at: last.point, velocity: CGPoint(x: 60, y: 0), translation: CGPoint(x: 17, y: 0)) {
            _ = element.perform(NSSelectorFromString("dragged:"), with: pan)
            lift(last, from: face)
        }
        XCTAssertTrue(session.wantsToClose)
    }

    /// Two thumbs that tap back from the end face, one down before the other
    /// has lifted: both count, though the face goes with the first.
    func testOverlappingTapsLeadBackFromTheEndFace() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        shelf = [("a", [Self.plain, Self.plain, Self.plain])]
        let (session, _) = try await open("a")
        session.goToChapterEnd()
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ReaderEndLayer(session: session))
        window.isHidden = false
        defer { window.isHidden = true }
        let isUp = await eventually { self.view("readerEndFace", in: window)?.bounds.width ?? 0 > 0 }
        XCTAssertTrue(isUp)
        let element = try XCTUnwrap(view("readerEndFace", in: window))
        let face = try XCTUnwrap(element.gestureRecognizers?.lazy.compactMap { $0 as? FingerTapRecognizer }.first)
        func thumb(y: CGFloat) -> HandTouch { HandTouch(CGPoint(x: element.bounds.width * 0.9, y: y)) }

        let first = thumb(y: 380), second = thumb(y: 460)
        land(first, on: face)
        land(second, on: face, beside: first)
        lift(first, from: face, beside: second)
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(session.counterText, "3 / 3")
        let isGone = await eventually { self.view("readerEndFace", in: window) == nil }
        XCTAssertTrue(isGone, "VoiceOver still finds it")
        XCTAssertTrue(element.window === window, "UIKit would drop the second thumb with it")
        XCTAssertFalse(element.isAccessibilityElement)
        lift(second, from: face)
        XCTAssertEqual(session.counterText, "2 / 3")
    }

    /// A finger that was down before the end face came slips as it taps, and
    /// the pager takes hold of its strip: the face stays, unless that leads
    /// to another page.
    func testAFingerLeftFromBeforeTheEndFace() async throws {
        shelf = [("a", [Self.plain, Self.plain, Self.strip])]
        let (session, _) = try await open("a")
        session.goToChapterEnd()
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        session.engineWillBeginDragging()
        session.engineDidChangeSpread(1, userInitiated: true)
        XCTAssertTrue(session.endReached)
        XCTAssertEqual(session.counterText, "3 / 3")
        session.engineDidChangeSpread(2, userInitiated: true)
        session.engineDidSettle(on: 2)
        XCTAssertTrue(session.endReached)
        session.engineWillBeginDragging()
        session.engineDidChangeSpread(1, userInitiated: true)
        session.engineDidSettle(on: 1)
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(session.counterText, "2 / 3")
    }
}
