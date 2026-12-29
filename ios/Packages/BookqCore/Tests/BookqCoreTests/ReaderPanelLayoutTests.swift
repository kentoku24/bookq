import XCTest
@testable import BookqCore

/// The reader's panel on every screen it has to fit, most of which no
/// simulator in CI has.
final class ReaderPanelLayoutTests: XCTestCase {

    private struct Screen: CustomStringConvertible {
        var width: CGFloat, height: CGFloat
        var top: CGFloat = 0, bottom: CGFloat = 0, sides: CGFloat = 0

        var isLandscape: Bool { width > height }
        var safeArea: CGRect {
            CGRect(x: sides, y: top, width: width - 2 * sides, height: height - top - bottom)
        }
        var description: String { "\(Int(width))x\(Int(height))" }
    }

    private let screens = [
        Screen(width: 320, height: 844, top: 47, bottom: 34),
        Screen(width: 375, height: 667, top: 20),
        Screen(width: 667, height: 375),
        Screen(width: 402, height: 874, top: 62, bottom: 34),
        Screen(width: 874, height: 402, bottom: 20, sides: 62),
        Screen(width: 440, height: 956, top: 62, bottom: 34),
        Screen(width: 956, height: 440, bottom: 20, sides: 62),
        Screen(width: 820, height: 1180, top: 24, bottom: 20),
        Screen(width: 1180, height: 820, top: 24, bottom: 20),
        Screen(width: 1032, height: 1376, top: 24, bottom: 20),
        Screen(width: 1376, height: 1032, top: 24, bottom: 20),
    ]

    /// Everything the panel can ever show at once in this orientation.
    private func everything(on screen: Screen) -> [ReaderControl] {
        ReaderControl.shown(in: .init(phase: .ready, isLandscape: screen.isLandscape,
                                      isSpread: screen.isLandscape, chapterCount: 2, sliderMax: 9,
                                      hasExternalDisplay: true, hasTitle: true))
    }

    private func layout(_ screen: Screen, _ controls: [ReaderControl]? = nil,
                        direction: ReadingDirection = .rightToLeft, titleHeight: CGFloat = 44,
                        counterWidth: CGFloat = 60,
                        chapterButtonWidth: CGFloat = 44,
                        drawerHeight: CGFloat = 0) -> ReaderPanelLayout {
        ReaderPanelLayout(screenHeight: screen.height, safeArea: screen.safeArea,
                          controls: controls ?? everything(on: screen), direction: direction,
                          titleHeight: titleHeight, counterWidth: counterWidth,
                          chapterButtonWidth: chapterButtonWidth, drawerHeight: drawerHeight)
    }

    private func checkApart(_ layout: ReaderPanelLayout, _ what: String) {
        let placed = Array(layout.frames)
        for (i, a) in placed.enumerated() {
            XCTAssertTrue(layout.panel.contains(a.value), "\(a.key) sticks out: \(what)")
            for b in placed[(i + 1)...] {
                // Neighbours touch; more than that is an overlap.
                let shared = a.value.intersection(b.value)
                XCTAssertTrue(shared.isNull || min(shared.width, shared.height) < 0.001,
                              "\(a.key) and \(b.key) overlap: \(what)")
            }
        }
    }

    func testButtonsSitWithinReach() throws {
        for screen in screens {
            for titleHeight in [44, 72] as [CGFloat] {
                let layout = layout(screen, titleHeight: titleHeight)
                let buttons = everything(on: screen).filter(\.isButton)
                XCTAssertGreaterThanOrEqual(buttons.count, screen.isLandscape ? 8 : 6)
                for button in buttons {
                    let frame = try XCTUnwrap(layout.frames[button], "\(button) on \(screen)")
                    XCTAssertGreaterThanOrEqual(frame.width, 44, "\(button) on \(screen)")
                    XCTAssertGreaterThanOrEqual(frame.height, 44, "\(button) on \(screen)")
                    XCTAssertGreaterThanOrEqual(frame.midY / screen.height,
                                                screen.isLandscape ? 0.5 : 0.6,
                                                "\(button) on \(screen)")
                }
            }
        }
    }

    func testEverythingStaysInsideThePanelAndApart() {
        for screen in screens {
            for titleHeight in [44, 72] as [CGFloat] {
                for direction in ReadingDirection.allCases {
                    // The counter of a short book, and one so wide that the
                    // title has to go on the low screens.
                    for counterWidth in [44, 200] as [CGFloat] {
                        let given = everything(on: screen)
                        // Words beside the arrows, where the screen is high enough.
                        let layout = layout(screen, direction: direction, titleHeight: titleHeight,
                                            counterWidth: counterWidth,
                                            chapterButtonWidth: screen.height < 500 ? 44 : 92)
                        let what = "\(screen), title \(titleHeight), counter \(counterWidth), \(direction)"
                        XCTAssertTrue(screen.safeArea.contains(layout.panel), what)
                        checkApart(layout, what)

                        let missing = given.filter { layout.frames[$0] == nil }
                        XCTAssertTrue(missing.isEmpty || (missing == [.title] && screen.height < 500),
                                      "\(missing) missing: \(what)")
                        XCTAssertEqual(layout.frames.count, given.count - missing.count, what)
                    }
                }
            }
        }
    }

    func testPanelLeavesThePageVisible() {
        XCTAssertEqual(layout(screens[3]).panel.minY, 652)
        XCTAssertEqual(layout(screens[1], titleHeight: 72).panel.minY, 451)
        XCTAssertEqual(layout(screens[4]).panel.minY, 282)
        for screen in screens {
            for titleHeight in [44, 72] as [CGFloat] {
                XCTAssertGreaterThanOrEqual(
                    layout(screen, titleHeight: titleHeight).panel.minY / screen.height,
                    screen.isLandscape ? 0.6 : 0.65, "\(screen), title \(titleHeight)")
            }
        }
    }

    func testLowScreensUseTwoRows() throws {
        func rows(_ screen: Screen) -> Int { Set(layout(screen).frames.values.map(\.midY)).count }
        XCTAssertEqual(rows(screens[2]), 2)
        XCTAssertEqual(rows(screens[4]), 2)
        XCTAssertEqual(rows(Screen(width: 700, height: 499)), 2)
        XCTAssertEqual(rows(Screen(width: 700, height: 500)), 4)

        // The scrubber comes first; the title takes what is left, if that is
        // enough to read anything.
        let roomy = layout(screens[2], counterWidth: 100)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(roomy.frames[.scrubber]).width, 320)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(roomy.frames[.title]).width, 80)
        let tight = layout(screens[2], counterWidth: 140)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(tight.frames[.scrubber]).width, 320)
        XCTAssertNil(tight.frames[.title])

        // Nothing but buttons: no empty row above them.
        XCTAssertEqual(layout(screens[4], [.close, .settings]).panel.height, 50)
        XCTAssertEqual(layout(screens[3], [.close, .settings]).panel.height, 50)
    }

    /// 見開きの組み: the pictures, and a row to take corrections back.
    func testThePairsDrawerKeepsTheButtonsInPlace() throws {
        func buttons(_ layout: ReaderPanelLayout) -> [ReaderControl: CGRect] {
            layout.frames.filter { $0.key.isButton && !$0.key.isChapterJump }
        }
        func open(_ screen: Screen, canUndo: Bool) -> ReaderPanelLayout {
            let low = ReaderPanelLayout.isLow(screenHeight: screen.height)
            return layout(screen, drawerHeight: ReaderDrawer.pairs.height(low: low, canUndo: canUndo))
        }
        let tablet = screens[8], closed = layout(tablet)
        XCTAssertEqual(closed.panel.minY, 612)
        XCTAssertNil(closed.drawer)
        XCTAssertNotNil(buttons(closed)[.pairs])
        for (canUndo, top, height) in [(false, 508, 104), (true, 464, 148)] as [(Bool, CGFloat, CGFloat)] {
            let opened = open(tablet, canUndo: canUndo)
            XCTAssertEqual(opened.panel.minY, top)
            XCTAssertEqual(opened.panel.maxY, closed.panel.maxY)
            XCTAssertEqual(buttons(opened), buttons(closed))
            XCTAssertEqual(Set(opened.frames.keys), Set(closed.frames.keys))
            let drawer = try XCTUnwrap(opened.drawer)
            XCTAssertEqual(drawer.height, height)
            XCTAssertEqual(drawer.maxY, try XCTUnwrap(opened.frames[.pairs]).minY)
            XCTAssertEqual(drawer.minY, try XCTUnwrap(opened.frames[.scrubber]).maxY)
            XCTAssertTrue(opened.panel.contains(drawer))
            checkApart(opened, "\(tablet), undo: \(canUndo)")
        }

        let phone = screens[4], low = layout(phone)
        XCTAssertEqual(low.panel.minY, 282)
        for (canUndo, top, height) in [(false, 242, 84), (true, 198, 128)] as [(Bool, CGFloat, CGFloat)] {
            let opened = open(phone, canUndo: canUndo)
            XCTAssertEqual(opened.panel.minY, top)
            XCTAssertEqual(opened.panel.maxY, low.panel.maxY)
            XCTAssertEqual(buttons(opened), buttons(low))
            XCTAssertEqual(Set(opened.frames.keys), Set(buttons(low).keys), "the upper row is still there")
            let drawer = try XCTUnwrap(opened.drawer)
            XCTAssertEqual(drawer.height, height)
            XCTAssertEqual(drawer.maxY, try XCTUnwrap(opened.frames[.pairs]).minY)
            XCTAssertTrue(opened.panel.contains(drawer))
        }
    }

    /// 明るさ: two rows upright, one beside the other on a phone on its side.
    func testTheLightDrawerKeepsTheButtonsInPlace() throws {
        func buttons(_ layout: ReaderPanelLayout) -> [ReaderControl: CGRect] {
            layout.frames.filter { $0.key.isButton && !$0.key.isChapterJump }
        }
        func open(_ screen: Screen) -> ReaderPanelLayout {
            let low = ReaderPanelLayout.isLow(screenHeight: screen.height)
            return layout(screen, drawerHeight: ReaderDrawer.light.height(low: low))
        }
        let high = layout(screens[3]), highOpen = open(screens[3])
        XCTAssertEqual(high.panel.minY, 652)
        XCTAssertEqual(highOpen.panel.minY, 564)
        XCTAssertNil(high.drawer)
        XCTAssertEqual(buttons(highOpen), buttons(high))
        XCTAssertEqual(buttons(high).count, 6)
        XCTAssertEqual(Set(highOpen.frames.keys), Set(high.frames.keys))
        let drawer = try XCTUnwrap(highOpen.drawer)
        XCTAssertEqual(drawer.height, 88)
        XCTAssertEqual(drawer.maxY, try XCTUnwrap(high.frames[.light]).minY)
        XCTAssertEqual(try XCTUnwrap(highOpen.frames[.scrubber]).maxY, drawer.minY)
        XCTAssertTrue(highOpen.panel.contains(drawer))

        let low = layout(screens[4]), lowOpen = open(screens[4])
        XCTAssertEqual(low.panel.minY, 282)
        XCTAssertEqual(lowOpen.panel, low.panel)
        XCTAssertEqual(buttons(lowOpen), buttons(low))
        XCTAssertEqual(buttons(low).count, 8)
        XCTAssertEqual(Set(lowOpen.frames.keys), Set(buttons(low).keys), "the upper row is still there")
        XCTAssertEqual(try XCTUnwrap(lowOpen.drawer).minY, try XCTUnwrap(low.frames[.scrubber]).minY)
        XCTAssertEqual(try XCTUnwrap(lowOpen.drawer).height, 44)

        // A book that failed to load, or has no pages: only buttons are left.
        for phase in [ReaderControl.State.Phase.failed, .empty] {
            let left = ReaderControl.shown(in: .init(phase: phase, isLandscape: true, isSpread: false,
                                                     chapterCount: 0, sliderMax: 0,
                                                     hasExternalDisplay: false, hasTitle: true))
            let closed = layout(screens[4], left)
            let opened = layout(screens[4], left, drawerHeight: ReaderDrawer.light.height(low: true))
            XCTAssertEqual(opened.panel, closed.panel, "\(phase)")
            XCTAssertEqual(buttons(opened), buttons(closed), "\(phase)")
            XCTAssertEqual(try XCTUnwrap(opened.drawer).maxY, try XCTUnwrap(opened.frames[.light]).minY)
            XCTAssertTrue(opened.panel.contains(try XCTUnwrap(opened.drawer)))
        }
    }

    /// A card instead of the pages keeps to the middle until it would lie
    /// under the panel.
    func testACardKeepsClearOfThePanel() {
        func middle(_ height: CGFloat, _ panelTop: CGFloat?) -> CGFloat {
            ReaderPanelLayout.cardMiddle(height: height, screen: 354, panelTop: panelTop)
        }
        XCTAssertEqual(middle(206, nil), 177)
        XCTAssertEqual(middle(206, 288), 177, "it just fits")
        XCTAssertEqual(middle(206, 287), 143.5)
        XCTAssertEqual(middle(206, 254), 127)
        XCTAssertEqual(middle(254, 254), 127)
        // Too high for that: from the top on, and never out of the screen.
        XCTAssertEqual(middle(300, 254), 158)
        XCTAssertEqual(middle(338, 254), 177)
    }

    func testButtonsWrapWhenTheyDoNotFit() {
        XCTAssertEqual(ReaderPanelLayout.rows(of: 6, in: 331), [6])
        XCTAssertEqual(ReaderPanelLayout.rows(of: 9, in: 331), [7, 2])
        XCTAssertEqual(ReaderPanelLayout.rows(of: 6, in: 276), [6])
        XCTAssertEqual(ReaderPanelLayout.rows(of: 7, in: 276), [6, 1])
        XCTAssertEqual(ReaderPanelLayout.rows(of: 0, in: 331), [])
    }

    /// No screen of the table is narrow enough for a second row yet.
    func testWrappedButtonsGetARowOfTheirOwn() {
        let buttons: [ReaderControl] = [.close, .overview, .spread, .pairs, .externalDisplay, .settings]
        let layout = layout(Screen(width: 280, height: 800), buttons)
        XCTAssertEqual(Set(layout.frames.keys), Set(buttons))
        checkApart(layout, "six buttons in 280 pt")
        let rows = Dictionary(grouping: buttons) { layout.frames[$0]?.minY ?? 0 }
            .sorted { $0.key < $1.key }.map(\.value)
        XCTAssertEqual(rows.map(\.count), [5, 1])
        XCTAssertEqual(rows.last, [.settings])
    }

    func testChapterButtonsFollowTheReadingDirection() throws {
        for screen in [screens[3], screens[4]] {
            func midX(_ control: ReaderControl, _ direction: ReadingDirection) throws -> CGFloat {
                try XCTUnwrap(layout(screen, direction: direction).frames[control]).midX
            }
            XCTAssertLessThan(try midX(.nextChapter, .rightToLeft),
                              try midX(.previousChapter, .rightToLeft), "\(screen)")
            XCTAssertGreaterThan(try midX(.nextChapter, .leftToRight),
                                 try midX(.previousChapter, .leftToRight), "\(screen)")
        }
    }
}
