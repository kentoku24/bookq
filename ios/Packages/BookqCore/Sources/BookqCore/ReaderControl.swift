import Foundation

/// Everything the reader's bottom panel can hold (#778).
///
/// One list so every later control (#763, #764, #771) is covered by the
/// same reach, overlap, accessibility and identity checks: each case carries
/// its stable UI-test identifier, its spoken name and whether it is a
/// button (a tap target laid out in the button rows).
@frozen public enum ReaderControl: String, CaseIterable, Sendable, Hashable {
    case close
    case overview
    case spreadToggle
    case offsetToggle
    case external
    case settings
    case previousChapter
    case nextChapter
    case slider
    case counter
    case title

    /// Existing identifiers are kept verbatim (UI tests and VoiceOver rely
    /// on them); `readerTitle` is the only new one.
    public var identifier: String {
        switch self {
        case .close: return "readerClose"
        case .overview: return "readerOverviewBtn"
        case .spreadToggle: return "readerSpreadToggle"
        case .offsetToggle: return "readerOffsetToggle"
        case .external: return "readerExternalBtn"
        case .settings: return "readerSettingsBtn"
        case .previousChapter: return "readerPrevChapterBtn"
        case .nextChapter: return "readerNextChapterBtn"
        case .slider: return "readerSlider"
        case .counter: return "readerCounter"
        case .title: return "readerTitle"
        }
    }

    /// Spoken name. Empty strings are never allowed (C13).
    public var label: String {
        switch self {
        case .close: return "閉じる"
        case .overview: return "ページ一覧"
        case .spreadToggle: return "見開き表示"
        case .offsetToggle: return "表紙を単独で表示"
        case .external: return "外部ディスプレイに表示"
        case .settings: return "読書設定"
        case .previousChapter: return "前の章"
        case .nextChapter: return "次の章"
        case .slider: return "ページ位置"
        case .counter: return "ページ数"
        case .title: return "題名"
        }
    }

    /// Tapped control laid out in the 44×44 button rows. The scrubber,
    /// counter and title are content inside the same panel, not buttons.
    public var isButton: Bool {
        switch self {
        case .close, .overview, .spreadToggle, .offsetToggle, .external,
             .settings, .previousChapter, .nextChapter:
            return true
        case .slider, .counter, .title:
            return false
        }
    }

    /// Drawing order inside the bottom panel. The scrubber is frontmost
    /// because its drag bubble deliberately leaves the scrubber frame
    /// upward and crosses the title/chapter/counter rows. The other
    /// controls tile disjoint frames and stay on the base layer.
    public var panelZIndex: Double {
        self == .slider ? 1 : 0
    }
}

/// Inputs to `ReaderControl.shown(_:)`: the reader state that decides
/// which controls exist. Pure so the table is pinned without UIKit.
public struct ReaderControlState: Equatable, Sendable {
    public enum Load: Equatable, Sendable {
        case loading, ready, empty, failed
    }

    public var load: Load
    public var isLandscape: Bool
    /// `pageMode == .spread` (landscape and spread enabled).
    public var isSpread: Bool
    /// The external-display button's rule: a screen is available, one is
    /// presenting, or the user switched projection off (so it can be
    /// switched back on).
    public var externalAvailable: Bool
    public var chapterCount: Int
    public var sliderMax: Int
    public var title: String

    public init(load: Load = .loading,
                isLandscape: Bool = false,
                isSpread: Bool = false,
                externalAvailable: Bool = false,
                chapterCount: Int = 1,
                sliderMax: Int = 0,
                title: String = "") {
        self.load = load
        self.isLandscape = isLandscape
        self.isSpread = isSpread
        self.externalAvailable = externalAvailable
        self.chapterCount = chapterCount
        self.sliderMax = sliderMax
        self.title = title
    }
}

extension ReaderControl {
    /// The controls shown for `state`, in the table fixed by #778.
    ///
    /// Chapter jumps appear as soon as the work has two or more chapters —
    /// no screen-height gate, so a landscape phone keeps them too. The
    /// title is omitted for a failed or empty load: the centered card has
    /// its own close button and on a 375 pt-high screen the title row would
    /// collide with it. Otherwise title comes whenever non-empty (loading
    /// included).
    public static func shown(_ state: ReaderControlState) -> [ReaderControl] {
        var shown: [ReaderControl] = [.close]
        if state.load == .ready { shown.append(.overview) }
        if state.isLandscape { shown.append(.spreadToggle) }
        if state.isLandscape && state.isSpread { shown.append(.offsetToggle) }
        if state.externalAvailable { shown.append(.external) }
        shown.append(.settings)
        if state.chapterCount >= 2 {
            shown.append(.previousChapter)
            shown.append(.nextChapter)
        }
        if state.sliderMax > 0 { shown.append(.slider) }
        if state.load == .ready { shown.append(.counter) }
        if !state.title.isEmpty, state.load != .failed, state.load != .empty {
            shown.append(.title)
        }
        return shown
    }
}
