/// Everything the reader's panel can show. The raw value is the
/// accessibility identifier, so UI tests find a control by the name the
/// layout knows it by, and two controls cannot share one.
///
/// The order of the cases is the order of the button row, left to right.
/// A new button belongs between `overview` and `settings`; it then falls
/// under the layout checks of `ReaderPanelLayoutTests` by itself.
@frozen public enum ReaderControl: String, CaseIterable, Sendable {
    case close = "readerClose"
    case overview = "readerOverviewBtn"
    case bookmark = "readerBookmarkBtn"
    case spread = "readerSpreadToggle"
    case coverAlone = "readerOffsetToggle"
    case externalDisplay = "readerExternalBtn"
    case light = "readerLightBtn"
    case settings = "readerSettingsBtn"
    case previousChapter = "readerPrevChapterBtn"
    case nextChapter = "readerNextChapterBtn"
    case scrubber = "readerSlider"
    case counter = "readerCounter"
    case title = "readerTitle"

    public var identifier: String { rawValue }

    /// The spoken name. The counter and the title are read out by their own
    /// text instead: "1 / 3" says more than "ページ数".
    public var label: String {
        switch self {
        case .close: return "閉じる"
        case .overview: return "ページ一覧"
        case .bookmark: return "しおり"
        case .spread: return "見開き表示"
        case .coverAlone: return "表紙を単独で表示"
        case .externalDisplay: return "外部ディスプレイに表示"
        case .light: return "明るさ"
        case .settings: return "読書設定"
        case .previousChapter: return "前の章"
        case .nextChapter: return "次の章"
        case .scrubber: return "ページ位置"
        case .counter: return "ページ数"
        case .title: return "題名"
        }
    }

    public var isButton: Bool {
        switch self {
        case .scrubber, .counter, .title: return false
        default: return true
        }
    }

    /// Sits beside the counter or the scrubber, not in the button row.
    public var isChapterJump: Bool {
        self == .previousChapter || self == .nextChapter
    }
}

// MARK: - What is shown when

extension ReaderControl {
    /// What the reader is in the middle of, as far as its controls care.
    public struct State: Equatable, Sendable {
        @frozen public enum Phase: CaseIterable, Sendable {
            case loading, ready, empty, failed
        }

        public var phase: Phase
        public var isLandscape: Bool
        /// Two pages side by side right now.
        public var isSpread: Bool
        public var chapterCount: Int
        /// Highest step of the chapter scrubber; 0 = nowhere to scrub to.
        public var sliderMax: Int
        /// A display can be projected to, is being projected to, or is
        /// switched off and has to stay reachable to be switched on again.
        public var hasExternalDisplay: Bool
        public var hasTitle: Bool

        public init(phase: Phase, isLandscape: Bool, isSpread: Bool, chapterCount: Int,
                    sliderMax: Int, hasExternalDisplay: Bool, hasTitle: Bool) {
            self.phase = phase
            self.isLandscape = isLandscape
            self.isSpread = isSpread
            self.chapterCount = chapterCount
            self.sliderMax = sliderMax
            self.hasExternalDisplay = hasExternalDisplay
            self.hasTitle = hasTitle
        }
    }

    /// The controls to show, in the order of the cases.
    public static func shown(in state: State) -> [ReaderControl] {
        allCases.filter { $0.isShown(in: state) }
    }

    private func isShown(in state: State) -> Bool {
        let isReady = state.phase == .ready
        switch self {
        case .close, .light, .settings: return true
        case .overview, .bookmark, .counter: return isReady
        case .spread: return state.isLandscape
        case .coverAlone: return state.isLandscape && state.isSpread
        case .externalDisplay: return state.hasExternalDisplay
        // An empty folder can have chapters too, but none to jump to.
        case .previousChapter, .nextChapter: return isReady && state.chapterCount > 1
        case .scrubber: return isReady && state.sliderMax > 0
        // The card of a failed or empty book sits in the middle; on a
        // screen 375 pt high a second row would reach under it.
        case .title: return state.hasTitle && (isReady || state.phase == .loading)
        }
    }
}
