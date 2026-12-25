import XCTest
@testable import BookqCore

/// Pins the bottom-panel geometry fixed by #778 for every screen size in
/// the issue's table.
final class ReaderPanelLayoutTests: XCTestCase {
    private struct Screen {
        let width: CGFloat
        let height: CGFloat
        let safe: ReaderPanelInsets
        var size: CGSize { CGSize(width: width, height: height) }
        var isLandscape: Bool { width > height }
        var safeFrame: CGRect {
            CGRect(x: safe.left, y: safe.top,
                   width: width - safe.left - safe.right,
                   height: height - safe.top - safe.bottom)
        }
    }

    private let screens: [Screen] = [
        Screen(width: 320, height: 844, safe: .init(top: 47, left: 0, bottom: 34, right: 0)),
        Screen(width: 375, height: 667, safe: .init(top: 20, left: 0, bottom: 0, right: 0)),
        Screen(width: 667, height: 375, safe: .zero),
        Screen(width: 402, height: 874, safe: .init(top: 62, left: 0, bottom: 34, right: 0)),
        Screen(width: 874, height: 402, safe: .init(top: 0, left: 62, bottom: 20, right: 62)),
        Screen(width: 440, height: 956, safe: .init(top: 62, left: 0, bottom: 34, right: 0)),
        Screen(width: 956, height: 440, safe: .init(top: 0, left: 62, bottom: 20, right: 62)),
        Screen(width: 820, height: 1180, safe: .init(top: 24, left: 0, bottom: 20, right: 0)),
        Screen(width: 1180, height: 820, safe: .init(top: 24, left: 0, bottom: 20, right: 0)),
        Screen(width: 1032, height: 1376, safe: .init(top: 24, left: 0, bottom: 20, right: 0)),
        Screen(width: 1376, height: 1032, safe: .init(top: 24, left: 0, bottom: 20, right: 0)),
    ]

    /// Controls present for this orientation: chapters >= 2, external
    /// display available.
    private func shownControls(landscape: Bool) -> Set<ReaderControl> {
        Set(ReaderControl.shown(ReaderControlState(
            load: .ready, isLandscape: landscape, isSpread: landscape,
            externalAvailable: true, chapterCount: 2, sliderMax: 11,
            title: "Title")))
    }

    private func layout(_ screen: Screen,
                        controls: Set<ReaderControl>? = nil,
                        direction: ReadingDirection = .rightToLeft,
                        titleHeight: CGFloat = 44,
                        counterWidth: CGFloat = 60,
                        chapterButtonWidth: CGFloat = 80) -> ReaderPanelLayout {
        ReaderPanelLayout(
            size: screen.size,
            safeArea: screen.safe,
            controls: controls ?? shownControls(landscape: screen.isLandscape),
            direction: direction,
            titleHeight: titleHeight,
            counterWidth: counterWidth,
            chapterButtonWidth: chapterButtonWidth)
    }

    private func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let width = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let height = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return width > 0.001 && height > 0.001
    }

    // MARK: - C2

    func testButtonsSitWithinReach() {
        for screen in screens {
            let landscape = screen.isLandscape
            let controls = shownControls(landscape: landscape)
            let result = layout(screen, controls: controls).layout()
            XCTAssertTrue(controls.contains(.spreadToggle) == landscape)
            XCTAssertTrue(controls.contains(.offsetToggle) == landscape)
            XCTAssertTrue(controls.contains(.external))
            let buttons = controls.filter(\.isButton)
            XCTAssertGreaterThanOrEqual(buttons.count, landscape ? 8 : 6)
            for control in buttons {
                guard let frame = result.frames[control] else {
                    XCTFail("missing frame for \(control) on \(screen.width)×\(screen.height)")
                    continue
                }
                XCTAssertGreaterThanOrEqual(frame.width, 44,
                                            "\(control) width on \(screen.width)×\(screen.height)")
                XCTAssertGreaterThanOrEqual(frame.height, 44,
                                            "\(control) height on \(screen.width)×\(screen.height)")
                let limit = (landscape ? 0.5 : 0.6) * screen.height
                XCTAssertGreaterThanOrEqual(
                    frame.midY, limit,
                    "\(control) midY \(frame.midY) above \(limit) on \(screen.width)×\(screen.height)")
            }
        }
    }

    // MARK: - C3

    func testEverythingStaysInsideThePanelAndApart() {
        for screen in screens {
            for titleHeight: CGFloat in [44, 72] {
                for direction in ReadingDirection.allCases {
                    let controls = Set(ReaderControl.allCases)
                    let result = layout(screen, controls: controls, direction: direction,
                                        titleHeight: titleHeight).layout()
                    let panel = result.panel
                    let safe = screen.safeFrame
                    let what = "\(screen.width)×\(screen.height) title \(titleHeight) \(direction)"
                    XCTAssertGreaterThanOrEqual(panel.minX, safe.minX - 0.001, what)
                    XCTAssertLessThanOrEqual(panel.maxX, safe.maxX + 0.001, what)
                    XCTAssertGreaterThanOrEqual(panel.minY, safe.minY - 0.001, what)
                    XCTAssertLessThanOrEqual(panel.maxY, safe.maxY + 0.001, what)

                    for control in controls {
                        guard let frame = result.frames[control] else {
                            // Only the title may be dropped, and only on a
                            // low screen where its 80 pt would shrink the
                            // scrubber below 320 pt.
                            XCTAssertEqual(control, .title, "missing \(control) \(what)")
                            XCTAssertTrue(layout(screen, controls: controls, direction: direction,
                                                 titleHeight: titleHeight).isLow,
                                          "title dropped on a high screen \(what)")
                            continue
                        }
                        XCTAssertGreaterThanOrEqual(frame.minX, panel.minX - 0.001,
                                                    "\(control) minX \(what)")
                        XCTAssertLessThanOrEqual(frame.maxX, panel.maxX + 0.001,
                                                 "\(control) maxX \(what)")
                        XCTAssertGreaterThanOrEqual(frame.minY, panel.minY - 0.001,
                                                    "\(control) minY \(what)")
                        XCTAssertLessThanOrEqual(frame.maxY, panel.maxY + 0.001,
                                                 "\(control) maxY \(what)")
                    }

                    let frames = Array(result.frames)
                    for i in frames.indices {
                        for j in frames.indices where j > i {
                            let (a, fa) = frames[i]
                            let (b, fb) = frames[j]
                            XCTAssertFalse(overlaps(fa, fb),
                                           "\(a) \(fa) overlaps \(b) \(fb) \(what)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - C4

    func testPanelLeavesThePageVisible() {
        func top(_ screen: Screen, titleHeight: CGFloat = 44) -> CGFloat {
            layout(screen, titleHeight: titleHeight).layout().panel.minY
        }
        let p402 = screens.first { $0.width == 402 && $0.height == 874 }!
        let p375 = screens.first { $0.width == 375 && $0.height == 667 }!
        let l874 = screens.first { $0.width == 874 && $0.height == 402 }!
        XCTAssertEqual(top(p402, titleHeight: 44), 652, accuracy: 0.001)
        XCTAssertEqual(top(p375, titleHeight: 72), 451, accuracy: 0.001)
        XCTAssertEqual(top(l874), 282, accuracy: 0.001)

        for screen in screens {
            let controls = shownControls(landscape: screen.isLandscape)
            let result = layout(screen, controls: controls, titleHeight: 44).layout()
            let limit = (screen.isLandscape ? 0.6 : 0.65) * screen.height
            XCTAssertGreaterThanOrEqual(
                result.panel.minY, limit,
                "panel top \(result.panel.minY) above \(limit) on \(screen.width)×\(screen.height)")
        }
    }

    // MARK: - C5

    private func midYCount(_ result: ReaderPanelLayout.Result) -> Int {
        Set(result.frames.values.map(\.midY)).count
    }

    func testLowScreensUseTwoRows() {
        for (width, height, safe) in [
            (CGFloat(667), CGFloat(375), ReaderPanelInsets.zero),
            (CGFloat(874), CGFloat(402), ReaderPanelInsets(top: 0, left: 62, bottom: 20, right: 62)),
            (CGFloat(700), CGFloat(499), ReaderPanelInsets.zero),
        ] {
            let screen = Screen(width: width, height: height, safe: safe)
            let result = layout(screen, controls: shownControls(landscape: true)).layout()
            XCTAssertEqual(midYCount(result), 2,
                           "low screen \(width)×\(height) should have two rows")
        }
        let high = Screen(width: 700, height: 500, safe: .zero)
        let result = layout(high, controls: shownControls(landscape: true)).layout()
        XCTAssertEqual(midYCount(result), 4, "500 pt-high screen should have four rows")

        // 667×375: chapter buttons and page count passed as 100 pt keep the
        // title and a 320 pt scrubber; at 140 pt the title is dropped so the
        // scrubber keeps its 320 pt.
        let low = Screen(width: 667, height: 375, safe: .zero)
        let controls = shownControls(landscape: true)
        let wide = layout(low, controls: controls, counterWidth: 100,
                          chapterButtonWidth: 100).layout()
        let scrubber = wide.frames[.slider]
        XCTAssertGreaterThanOrEqual(scrubber?.width ?? 0, 320)
        XCTAssertNotNil(wide.frames[.title])

        let narrow = layout(low, controls: controls, counterWidth: 140,
                            chapterButtonWidth: 100).layout()
        XCTAssertGreaterThanOrEqual(narrow.frames[.slider]?.width ?? 0, 320)
        XCTAssertNil(narrow.frames[.title])
    }

    // MARK: - C6

    func testButtonsWrapWhenTheyDoNotFit() {
        XCTAssertEqual(ReaderPanelLayout.buttonRows(count: 6, width: 331), [6])
        XCTAssertEqual(ReaderPanelLayout.buttonRows(count: 9, width: 331), [7, 2])
        XCTAssertEqual(ReaderPanelLayout.buttonRows(count: 6, width: 276), [6])
        XCTAssertEqual(ReaderPanelLayout.buttonRows(count: 7, width: 276), [6, 1])
        XCTAssertEqual(ReaderPanelLayout.buttonRows(count: 0, width: 331), [])
    }

    // MARK: - C7

    func testChapterButtonsFollowTheReadingDirection() {
        for (width, height, safe) in [
            (CGFloat(402), CGFloat(874),
             ReaderPanelInsets(top: 62, left: 0, bottom: 34, right: 0)),
            (CGFloat(874), CGFloat(402),
             ReaderPanelInsets(top: 0, left: 62, bottom: 20, right: 62)),
        ] {
            let screen = Screen(width: width, height: height, safe: safe)
            let controls = shownControls(landscape: screen.isLandscape)
            for direction in ReadingDirection.allCases {
                let result = layout(screen, controls: controls, direction: direction).layout()
                guard let previous = result.frames[.previousChapter],
                      let next = result.frames[.nextChapter] else {
                    XCTFail("missing chapter buttons on \(width)×\(height) \(direction)")
                    continue
                }
                if direction == .rightToLeft {
                    XCTAssertLessThan(next.minX, previous.minX,
                                      "RTL next should be left of previous on \(width)×\(height)")
                } else {
                    XCTAssertLessThan(previous.minX, next.minX,
                                      "LTR previous should be left of next on \(width)×\(height)")
                }
            }
        }
    }
}
