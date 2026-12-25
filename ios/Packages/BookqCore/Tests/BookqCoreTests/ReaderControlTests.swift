import XCTest
@testable import BookqCore

/// Which controls the reader's panel offers in which state.
final class ReaderControlTests: XCTestCase {

    /// A book of one chapter on a phone held upright; each case changes
    /// what it is about.
    private func shown(_ change: (inout ReaderControl.State) -> Void = { _ in }) -> [ReaderControl] {
        var state = ReaderControl.State(phase: .ready, isLandscape: false, isSpread: false,
                                        chapterCount: 1, sliderMax: 9,
                                        hasExternalDisplay: false, hasTitle: true)
        change(&state)
        return ReaderControl.shown(in: state)
    }

    func testShownControlsByState() {
        let portrait: [ReaderControl] = [.close, .overview, .bookmark, .light, .settings, .scrubber, .counter, .title]
        XCTAssertEqual(shown(), portrait)

        // Chapter jumps need somewhere to jump to; a phone on its side has
        // them too.
        XCTAssertEqual(shown { $0.chapterCount = 0 }, portrait)
        XCTAssertEqual(shown { $0.chapterCount = 2 },
                       [.close, .overview, .bookmark, .light, .settings, .previousChapter, .nextChapter,
                        .scrubber, .counter, .title])
        XCTAssertEqual(shown { $0.isLandscape = true; $0.isSpread = true; $0.chapterCount = 2 },
                       [.close, .overview, .bookmark, .spread, .coverAlone, .light, .settings,
                        .previousChapter, .nextChapter, .scrubber, .counter, .title])
        let low = ReaderPanelLayout(screenHeight: 402,
                                    safeArea: CGRect(x: 62, y: 0, width: 750, height: 382),
                                    controls: shown { $0.isLandscape = true; $0.chapterCount = 2 },
                                    direction: .rightToLeft, titleHeight: 44, counterWidth: 60,
                                    chapterButtonWidth: 44)
        XCTAssertNotNil(low.frames[.previousChapter])
        XCTAssertNotNil(low.frames[.nextChapter])

        // The spread belongs to landscape, its cover to an actual spread.
        XCTAssertEqual(shown { $0.isLandscape = true },
                       [.close, .overview, .bookmark, .spread, .light, .settings, .scrubber, .counter, .title])
        XCTAssertEqual(shown { $0.isSpread = true }, portrait)

        XCTAssertEqual(shown { $0.sliderMax = 0 },
                       [.close, .overview, .bookmark, .light, .settings, .counter, .title])
        XCTAssertEqual(shown { $0.sliderMax = 1 }, portrait)
        XCTAssertEqual(shown { $0.hasTitle = false },
                       [.close, .overview, .bookmark, .light, .settings, .scrubber, .counter])
        XCTAssertEqual(shown { $0.hasExternalDisplay = true },
                       [.close, .overview, .bookmark, .externalDisplay, .light, .settings, .scrubber, .counter, .title])

        XCTAssertEqual(shown { $0.phase = .loading }, [.close, .light, .settings, .title])
        XCTAssertEqual(shown { $0.phase = .loading; $0.hasTitle = false }, [.close, .light, .settings])
        XCTAssertEqual(shown { $0.phase = .loading; $0.isLandscape = true; $0.isSpread = true },
                       [.close, .spread, .coverAlone, .light, .settings, .title])
        for phase in [ReaderControl.State.Phase.failed, .empty] {
            XCTAssertEqual(shown { $0.phase = phase }, [.close, .light, .settings])
            XCTAssertEqual(shown { $0.phase = phase; $0.chapterCount = 2 }, [.close, .light, .settings])
        }
    }

    /// Dark enough to read by is something to ask for in any state, a book
    /// that failed to load included.
    func testTheLightButtonIsAlwaysThere() {
        for phase in ReaderControl.State.Phase.allCases {
            for isLandscape in [false, true] {
                let controls = shown { $0.phase = phase; $0.isLandscape = isLandscape }
                XCTAssertTrue(controls.contains(.light), "\(phase), landscape \(isLandscape)")
            }
        }
        XCTAssertTrue(ReaderControl.light.isButton)
        XCTAssertEqual(ReaderControl.light.identifier, "readerLightBtn")
        XCTAssertEqual(ReaderControl.light.label, "明るさ")
    }

    /// There is nothing to bookmark until the pages are there.
    func testTheBookmarkButtonNeedsALoadedBook() throws {
        for landscape in [false, true] {
            func controls(_ phase: ReaderControl.State.Phase) -> [ReaderControl] {
                shown { $0.phase = phase; $0.isLandscape = landscape; $0.isSpread = landscape }
            }
            let buttons = controls(.ready).filter(\.isButton)
            let overview = try XCTUnwrap(buttons.firstIndex(of: .overview))
            XCTAssertEqual(buttons[overview + 1], .bookmark)
            for phase in ReaderControl.State.Phase.allCases where phase != .ready {
                XCTAssertFalse(controls(phase).contains(.bookmark), "\(phase)")
            }
        }
        XCTAssertEqual(ReaderControl.bookmark.identifier, "readerBookmarkBtn")
        XCTAssertEqual(ReaderControl.bookmark.label, "しおり")
    }

    func testIdentifiersAndLabels() {
        let all = ReaderControl.allCases
        for control in all {
            XCTAssertTrue(control.identifier.hasPrefix("reader"), control.identifier)
            XCTAssertFalse(control.label.isEmpty, control.identifier)
        }
        XCTAssertEqual(Set(all.map(\.identifier)).count, all.count)

        // What UI tests and scripts already know these controls by.
        let known: [ReaderControl: String] = [
            .close: "readerClose", .overview: "readerOverviewBtn",
            .spread: "readerSpreadToggle", .coverAlone: "readerOffsetToggle",
            .externalDisplay: "readerExternalBtn", .settings: "readerSettingsBtn",
            .previousChapter: "readerPrevChapterBtn", .nextChapter: "readerNextChapterBtn",
            .scrubber: "readerSlider", .counter: "readerCounter",
        ]
        XCTAssertEqual(known.count, 10)
        for (control, identifier) in known { XCTAssertEqual(control.identifier, identifier) }
        XCTAssertEqual(ReaderControl.title.identifier, "readerTitle")
    }
}
