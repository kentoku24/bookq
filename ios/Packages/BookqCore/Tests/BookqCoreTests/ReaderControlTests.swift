import XCTest
@testable import BookqCore

/// Pins the control table and identities fixed by #778.
final class ReaderControlTests: XCTestCase {
    private func state(load: ReaderControlState.Load = .ready,
                       landscape: Bool = false,
                       spread: Bool = false,
                       external: Bool = false,
                       chapters: Int = 1,
                       sliderMax: Int = 0,
                       title: String = "Book") -> ReaderControlState {
        ReaderControlState(load: load, isLandscape: landscape, isSpread: spread,
                           externalAvailable: external, chapterCount: chapters,
                           sliderMax: sliderMax, title: title)
    }

    /// Every row of the "決めたこと" table and its boundary.
    func testShownControlsByState() {
        // Close and settings are always there; loading has no overview,
        // scrubber or counter.
        let loading = Set(ReaderControl.shown(state(load: .loading, title: "")))
        XCTAssertTrue(loading.contains(.close))
        XCTAssertTrue(loading.contains(.settings))
        XCTAssertFalse(loading.contains(.overview))
        XCTAssertFalse(loading.contains(.slider))
        XCTAssertFalse(loading.contains(.counter))

        // A non-empty title shows while loading, but never on failure or an
        // empty folder.
        XCTAssertTrue(Set(ReaderControl.shown(state(load: .loading, title: "Book")))
            .contains(.title))
        for load in [ReaderControlState.Load.failed, .empty] {
            let shown = Set(ReaderControl.shown(state(load: load, chapters: 2,
                                                      sliderMax: 3, title: "Book")))
            XCTAssertFalse(shown.contains(.title), "\(load)")
            XCTAssertTrue(shown.contains(.close), "\(load)")
            XCTAssertTrue(shown.contains(.settings), "\(load)")
            XCTAssertFalse(shown.contains(.overview), "\(load)")
            XCTAssertFalse(shown.contains(.counter), "\(load)")
        }

        // Ready adds overview and counter; slider appears with sliderMax > 0.
        let ready = Set(ReaderControl.shown(state(load: .ready, title: "Book")))
        XCTAssertTrue(ready.contains(.overview))
        XCTAssertTrue(ready.contains(.counter))
        XCTAssertTrue(ready.contains(.title))
        XCTAssertFalse(ready.contains(.slider))
        let oneStop = Set(ReaderControl.shown(state(sliderMax: 1)))
        XCTAssertTrue(oneStop.contains(.slider))

        // Portrait has no spread toggle. Landscape single page has the
        // spread toggle, but not the cover-solo toggle.
        let portrait = Set(ReaderControl.shown(state(landscape: false, spread: false)))
        XCTAssertFalse(portrait.contains(.spreadToggle))
        XCTAssertFalse(portrait.contains(.offsetToggle))
        let landscapeSingle = Set(ReaderControl.shown(state(landscape: true, spread: false)))
        XCTAssertTrue(landscapeSingle.contains(.spreadToggle))
        XCTAssertFalse(landscapeSingle.contains(.offsetToggle))
        let landscapeSpread = Set(ReaderControl.shown(state(landscape: true, spread: true)))
        XCTAssertTrue(landscapeSpread.contains(.spreadToggle))
        XCTAssertTrue(landscapeSpread.contains(.offsetToggle))

        // External display follows its button's availability rule.
        XCTAssertFalse(Set(ReaderControl.shown(state(external: false))).contains(.external))
        XCTAssertTrue(Set(ReaderControl.shown(state(external: true))).contains(.external))

        // One chapter has no chapter jumps; two chapters (even a 402 pt-high
        // landscape phone) have both.
        let oneChapter = Set(ReaderControl.shown(state(landscape: true, chapters: 1)))
        XCTAssertFalse(oneChapter.contains(.previousChapter))
        XCTAssertFalse(oneChapter.contains(.nextChapter))
        let twoChapters = Set(ReaderControl.shown(
            state(landscape: true, spread: true, chapters: 2)))
        XCTAssertTrue(twoChapters.contains(.previousChapter))
        XCTAssertTrue(twoChapters.contains(.nextChapter))

        // An empty title is not shown.
        XCTAssertFalse(Set(ReaderControl.shown(state(title: ""))).contains(.title))
    }

    /// The scrubber's drag bubble leaves its frame upward; no title,
    /// chapter jump or counter in the rows it crosses may paint over the
    /// destination page preview.
    func testSliderIsThePanelFrontLayer() {
        XCTAssertEqual(ReaderControl.slider.panelZIndex, 1)
        for control in ReaderControl.allCases where control != .slider {
            XCTAssertLessThan(control.panelZIndex, ReaderControl.slider.panelZIndex,
                              "\(control) must not cover the scrubber preview")
        }
    }

    func testIdentifiersAndLabels() {
        let all = ReaderControl.allCases
        let identifiers = all.map(\.identifier)
        XCTAssertEqual(Set(identifiers).count, all.count, "duplicate identifiers")
        for control in all {
            XCTAssertTrue(control.identifier.hasPrefix("reader"),
                          "\(control) identifier must start with reader: \(control.identifier)")
            XCTAssertFalse(control.label.isEmpty, "\(control) has no spoken name")
            XCTAssertGreaterThanOrEqual(control.label.count, 1)
        }

        // The ten existing identifiers keep their names; title is new.
        let expected: [ReaderControl: String] = [
            .close: "readerClose",
            .overview: "readerOverviewBtn",
            .spreadToggle: "readerSpreadToggle",
            .offsetToggle: "readerOffsetToggle",
            .external: "readerExternalBtn",
            .settings: "readerSettingsBtn",
            .previousChapter: "readerPrevChapterBtn",
            .nextChapter: "readerNextChapterBtn",
            .slider: "readerSlider",
            .counter: "readerCounter",
            .title: "readerTitle",
        ]
        XCTAssertEqual(Set(identifiers), Set(expected.values))
        for (control, identifier) in expected {
            XCTAssertEqual(control.identifier, identifier)
        }

        // Button order stays the one fixed by #778: later controls insert
        // between overview and settings.
        XCTAssertEqual(all.filter(\.isButton), [
            .close, .overview, .spreadToggle, .offsetToggle, .external, .settings,
            .previousChapter, .nextChapter,
        ])
        XCTAssertFalse(ReaderControl.slider.isButton)
        XCTAssertFalse(ReaderControl.counter.isButton)
        XCTAssertFalse(ReaderControl.title.isButton)
    }
}
