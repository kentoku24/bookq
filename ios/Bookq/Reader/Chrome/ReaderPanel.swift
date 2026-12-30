import BookqCore
import SwiftUI

/// Where the panel begins, from the top of the safe area; nil while there is
/// none.
struct ReaderPanelTop: PreferenceKey {
    static let defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = value ?? nextValue()
    }
}

/// Everything there is to operate while reading, in one panel at the bottom:
/// the upper part of the page stays in view and the thumb of the hand that
/// holds the phone reaches every button.
///
/// This view decides nothing. `ReaderControl.shown` says what to show and
/// `ReaderPanelLayout` where; it draws the controls into those frames.
///
/// It observes `ExternalDisplayStore` for the projection button, and so
/// draws itself again whenever the reader publishes to the display. It only
/// exists while the chrome is up, and follows the page number then anyway.
struct ReaderPanel: View {
    let session: ReaderSession
    let onClose: () -> Void

    @EnvironmentObject private var external: ExternalDisplayStore
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        GeometryReader { proxy in
            let screenHeight = proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
            let low = ReaderPanelLayout.isLow(screenHeight: screenHeight)
            let text = ReaderPanelText(textSize)
            let layout = ReaderPanelLayout(
                screenHeight: screenHeight,
                safeArea: CGRect(origin: .zero, size: proxy.size),
                controls: controls,
                direction: session.direction,
                titleHeight: text.titleHeight(hasChapter: chapterTitle != nil),
                counterWidth: text.counterWidth(session.counterText),
                chapterButtonWidth: bareArrows(low)
                    ? ReaderPanelLayout.target
                    : text.chapterButtonWidth(ReaderControl.nextChapter.label),
                drawerHeight: drawerHeight(low: low))
            panel(layout, low: low)
                .preference(key: ReaderPanelTop.self, value: layout.panel.minY)
        }
    }

    private func drawerHeight(low: Bool) -> CGFloat {
        guard let drawer = session.openDrawer else { return 0 }
        return drawer.height(low: low, canUndo: drawer == .pairs && session.hasPairCorrections)
    }

    /// "次の章" beside its arrow leaves no room for the counter in 320 pt at
    /// the accessibility sizes, nor for the scrubber on a low screen.
    private func bareArrows(_ low: Bool) -> Bool {
        low || textSize.isAccessibilitySize
    }

    private func panel(_ layout: ReaderPanelLayout, low: Bool) -> some View {
        ZStack {
            // Takes the touches beside the controls: nobody else there, a
            // button up to about 20 pt away would, and the first one closes
            // the book.
            Color.clear
                .contentShape(Self.shape)
                .onTapGesture {}
                .accessibilityHidden(true)
            ForEach(controls.filter { layout.frames[$0] != nil }, id: \.self) { control in
                let frame = layout.frames[control] ?? .zero
                view(for: control, low: low)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX - layout.panel.minX, y: frame.midY - layout.panel.minY)
                    // The scrubber's bubble covers the rows above it.
                    .zIndex(control == .scrubber ? 1 : 0)
            }
            if let drawer = session.openDrawer, let frame = layout.drawer {
                view(for: drawer, low: low)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX - layout.panel.minX, y: frame.midY - layout.panel.minY)
                    .transition(.opacity)
            }
        }
        .frame(width: layout.panel.width, height: layout.panel.height)
        .readerChromeSurface(Self.shape)
        // A near-miss on the panel must not fall through and turn a page.
        .contentShape(Self.shape)
        // In this order: an identifier on something that is not a container
        // yet goes to every control inside.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("readerPanel")
        .position(x: layout.panel.midX, y: layout.panel.midY)
    }

    // MARK: - State

    private var controls: [ReaderControl] {
        Self.controls(for: session, hasExternalDisplay: external.accessoryAvailable
            || external.connected || !external.userEnabled)
    }

    static func controls(for session: ReaderSession, hasExternalDisplay: Bool) -> [ReaderControl] {
        ReaderControl.shown(in: .init(
            phase: phase(of: session),
            isLandscape: session.isLandscape,
            isSpread: session.pageMode == .spread,
            chapterCount: session.work?.chapters.count ?? 0,
            sliderMax: session.sliderMax,
            hasExternalDisplay: hasExternalDisplay,
            hasTitle: !session.workTitle.isEmpty))
    }

    private static func phase(of session: ReaderSession) -> ReaderControl.State.Phase {
        switch session.loadState {
        case .loading: return .loading
        case .ready: return .ready
        case .empty: return .empty
        case .failed: return .failed
        }
    }

    private var chapterTitle: String? {
        session.chapterTitle.flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: - Controls

    @ViewBuilder
    private func view(for control: ReaderControl, low: Bool) -> some View {
        switch control {
        case .close:
            icon(control, "xmark", action: onClose)
        case .overview:
            // OverviewView animates its own entrance (Reduce Motion aware).
            icon(control, "square.grid.3x3") { session.overviewPresented = true }
        case .bookmark:
            let on = session.isSpreadBookmarked
            toggle(control, on ? "bookmark.fill" : "bookmark", isOn: on) { session.toggleBookmark() }
                // The end face has no page to put one on.
                .disabled(session.endReached)
        case .spread:
            let on = session.prefs.landscapeSpread
            toggle(control, "book.pages", isOn: on) { session.setLandscapeSpread(!on) }
        case .pairs:
            opener(control, "rectangle.split.2x1", of: .pairs)
                // The end face covers the pages.
                .disabled(session.loadState != .ready || session.endReached)
        case .externalDisplay:
            let on = external.userEnabled
            toggle(control, external.connected && on ? "tv.fill" : "tv", isOn: on) {
                external.userEnabled.toggle()
            }
        case .light:
            opener(control, "sun.max", of: .light)
        case .settings:
            icon(control, "textformat.size") { session.settingsPresented = true }
        case .previousChapter:
            chapterButton(control, enabled: session.hasPreviousChapter, low: low) {
                session.goToPreviousChapter()
            }
        case .nextChapter:
            chapterButton(control, enabled: session.hasNextChapter, low: low) {
                session.goToNextChapter()
            }
        case .scrubber:
            ReaderScrubber(session: session)
        case .counter:
            counter
        case .title:
            title(oneLine: low)
        }
    }

    @ViewBuilder
    private func view(for drawer: ReaderDrawer, low: Bool) -> some View {
        switch drawer {
        case .pairs: ReaderPairsDrawer(session: session, low: low)
        case .light: ReaderLightDrawer(session: session, low: low)
        }
    }

    private func icon(_ control: ReaderControl, _ systemName: String, isOn: Bool = false,
                      action: @escaping () -> Void) -> some View {
        WakingButton(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary))
        .accessibilityLabel(control.label)
        .accessibilityIdentifier(control.identifier)
    }

    /// Constant glyph; the accent tint carries the on/off state.
    private func toggle(_ control: ReaderControl, _ systemName: String, isOn: Bool,
                        action: @escaping () -> Void) -> some View {
        icon(control, systemName, isOn: isOn, action: action)
            .accessibilityValue(isOn ? "オン" : "オフ")
    }

    /// Opens its drawer above the buttons, and closes it again.
    private func opener(_ control: ReaderControl, _ systemName: String,
                        of drawer: ReaderDrawer) -> some View {
        let isOpen = session.openDrawer == drawer
        return icon(control, systemName, isOn: isOpen) {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.26)) {
                session.toggleDrawer(drawer)
            }
        }
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    /// The arrow points where the chapter lies: the next one is on the left
    /// in manga, like the chapter's end on the scrubber.
    private func chapterButton(_ control: ReaderControl, enabled: Bool, low: Bool,
                               action: @escaping () -> Void) -> some View {
        let isLeft = (control == .nextChapter) == (session.direction == .rightToLeft)
        return WakingButton(action: action) {
            HStack(spacing: ReaderPanelText.arrowSpacing) {
                if isLeft { Image(systemName: "chevron.left") }
                if !bareArrows(low) { Text(control.label) }
                if !isLeft { Image(systemName: "chevron.right") }
            }
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        .disabled(!enabled)
        .accessibilityLabel(control.label)
        .accessibilityIdentifier(control.identifier)
    }

    /// `N / M` exactly as the session formats it — UI tests compare the
    /// label verbatim, so no accessibility label override here.
    private var counter: some View {
        Text(session.counterText)
            .font(.footnote.monospacedDigit().weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .accessibilityIdentifier(ReaderControl.counter.identifier)
    }

    /// Work name over the chapter name; in one line where there is only one.
    @ViewBuilder
    private func title(oneLine: Bool) -> some View {
        Group {
            if oneLine {
                Text([session.workTitle, chapterTitle].compactMap { $0 }.joined(separator: "  "))
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    Text(session.workTitle)
                        .font(.subheadline.weight(.semibold))
                    if let chapterTitle {
                        Text(chapterTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(ReaderControl.title.identifier)
    }
}

/// Sizes of the panel's texts, for the layout that has to know them before
/// SwiftUI has laid anything out. Measuring the views instead would show
/// each new counter once in the frame of the old one.
@MainActor
struct ReaderPanelText {
    static let arrowSpacing: CGFloat = 3
    private static let titlePadding: CGFloat = 4
    private static let chapterButtonPadding: CGFloat = 10

    private let traits: UITraitCollection

    init(_ size: DynamicTypeSize) {
        traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
    }

    private func pointSize(_ style: UIFont.TextStyle) -> CGFloat {
        UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize
    }

    private func width(_ text: String, _ font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    func titleHeight(hasChapter: Bool) -> CGFloat {
        let lines: [UIFont.TextStyle] = hasChapter ? [.subheadline, .caption1] : [.subheadline]
        return lines.reduce(2 * Self.titlePadding) {
            $0 + UIFont.preferredFont(forTextStyle: $1, compatibleWith: traits).lineHeight.rounded(.up)
        }
    }

    func counterWidth(_ text: String) -> CGFloat {
        // One spare point: a width that is short by a rounding would scale
        // the text down.
        width(text, .monospacedDigitSystemFont(ofSize: pointSize(.footnote), weight: .semibold)) + 1
    }

    func chapterButtonWidth(_ title: String) -> CGFloat {
        let font = UIFont.systemFont(ofSize: pointSize(.footnote), weight: .semibold)
        let arrow = UIImage(systemName: "chevron.left",
                            withConfiguration: UIImage.SymbolConfiguration(font: font))?.size.width ?? 0
        return width(title, font) + arrow.rounded(.up) + Self.arrowSpacing
            + 2 * Self.chapterButtonPadding
    }
}
