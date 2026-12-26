import BookqCore
import SwiftUI
import UIKit

/// Reader chrome (#744, #778): one panel at the bottom of the screen holds
/// every reading control — close, overview, spread/cover toggles, external
/// display, settings, chapter jumps, the scrubber, page count and title.
/// Portrait and landscape use the same panel; a screen shorter than 500 pt
/// folds title/chapters/scrubber/counter onto one line with the buttons on
/// the next row.
///
/// The panel's geometry is computed by `ReaderPanelLayout` in BookqCore
/// (the same pure rules unit-tested for every screen size) and the views
/// here are placed at those frames. Hidden chrome is not rendered at all —
/// an opacity-0 control would still `exist` for XCUITest and VoiceOver.
/// Only the panel itself takes touches; every transparent area outside it
/// passes the touch through to the pager below.
struct ReaderChrome: View {
    let session: ReaderSession
    let onClose: () -> Void

    init(session: ReaderSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var external: ExternalDisplayStore

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack(alignment: .topLeading) {
                if session.chromeVisible {
                    panel(size: size)
                        .transition(slideFromBottom)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .ignoresSafeArea()
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.26),
                   value: session.chromeVisible)
        .environment(\.colorScheme, session.prefs.background.chromeColorScheme)
        .tint(Theme.accent)
    }

    /// Opacity plus a short drift from the bottom edge. Reduce Motion
    /// keeps only the fade.
    private var slideFromBottom: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .opacity.combined(with: .offset(y: 14))
    }

    // MARK: - Panel

    private func panel(size: CGSize) -> some View {
        let controls = shownControls
        let metrics = metrics(size: size)
        let layout = ReaderPanelLayout(
            size: size,
            safeArea: screenInsets,
            controls: Set(controls),
            direction: session.prefs.direction,
            titleHeight: metrics.titleHeight,
            counterWidth: metrics.counterWidth,
            chapterButtonWidth: metrics.chapterButtonWidth)
        let result = layout.layout()
        let panel = result.panel
        return ZStack(alignment: .topLeading) {
            // The panel catches every touch inside it: an empty spot must
            // neither turn the page underneath nor dismiss the chrome.
            Color.clear
                .frame(width: panel.width, height: panel.height)
                .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .onTapGesture {}
                .accessibilityHidden(true)
            ForEach(controls, id: \.self) { control in
                if let frame = result.frames[control] {
                    controlView(control, frame: frame, metrics: metrics)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX - panel.minX,
                                  y: frame.midY - panel.minY)
                        .zIndex(control.panelZIndex)
                }
            }
        }
        .frame(width: panel.width, height: panel.height, alignment: .topLeading)
        .readerChromeSurface(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        // .contain must precede the identifier: applying it later would
        // overwrite the identifiers of the controls inside.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("readerPanel")
        .position(x: panel.midX, y: panel.midY)
    }

    private var shownControls: [ReaderControl] {
        let load: ReaderControlState.Load
        switch session.loadState {
        case .loading: load = .loading
        case .ready: load = .ready
        case .empty: load = .empty
        case .failed: load = .failed
        }
        return ReaderControl.shown(ReaderControlState(
            load: load,
            isLandscape: session.isLandscape,
            isSpread: session.pageMode == .spread,
            externalAvailable: external.accessoryAvailable || external.connected
                || !external.userEnabled,
            chapterCount: session.work?.chapters.count ?? 0,
            sliderMax: session.sliderMax,
            title: session.workTitle))
    }

    /// Safe-area insets in screen points. The geometry reader ignores the
    /// safe area so the panel can be positioned in full-screen coordinates;
    /// the window still carries the current insets.
    private var screenInsets: ReaderPanelInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first
        let insets = window?.safeAreaInsets ?? .zero
        return ReaderPanelInsets(top: insets.top, left: insets.left,
                                 bottom: insets.bottom, right: insets.right)
    }

    // MARK: - Measured input for the pure layout

    private struct PanelMetrics {
        let isLow: Bool
        let arrowOnlyChapters: Bool
        let titleHeight: CGFloat
        let counterWidth: CGFloat
        let chapterButtonWidth: CGFloat
        let titleLabel: String
    }

    private func metrics(size: CGSize) -> PanelMetrics {
        let isLow = size.height < ReaderPanelLayout.lowScreenHeight
        let arrowOnly = dynamicTypeSize.isAccessibilitySize || isLow
        let capped = dynamicTypeSize > .accessibility1 ? .accessibility1 : dynamicTypeSize
        let trait = UITraitCollection(
            preferredContentSizeCategory: Self.uiCategory(capped))
        let titleFont = Self.scaledFont(.subheadline, weight: .semibold, trait: trait)
        let captionFont = Self.scaledFont(.caption1, weight: .regular, trait: trait)
        let counterFont = Self.monospacedFont(.footnote, weight: .semibold, trait: trait)
        let chapterFont = Self.scaledFont(.footnote, weight: .semibold, trait: trait)

        let chapter = session.chapterTitle ?? ""
        let titleLines = (!isLow && !chapter.isEmpty) ? 2 : 1
        let titleHeight = max(ReaderPanelLayout.rowHeight,
                              ceil(titleFont.lineHeight)
                              + (titleLines == 2 ? ceil(captionFont.lineHeight) : 0) + 2)
        let counterWidth = ceil(Self.textWidth(session.counterText, font: counterFont)) + 4
        let chapterTextWidth = max(Self.textWidth(ReaderControl.previousChapter.label,
                                                  font: chapterFont),
                                   Self.textWidth(ReaderControl.nextChapter.label,
                                                  font: chapterFont))
        // Horizontal padding 10+10, chevron ~10, spacing 3.
        let chapterButtonWidth = arrowOnly
            ? ReaderPanelLayout.buttonSize
            : max(ReaderPanelLayout.buttonSize, ceil(chapterTextWidth) + 33)
        let titleLabel = chapter.isEmpty ? session.workTitle
            : "\(session.workTitle) \(chapter)"
        return PanelMetrics(isLow: isLow, arrowOnlyChapters: arrowOnly,
                            titleHeight: titleHeight, counterWidth: counterWidth,
                            chapterButtonWidth: chapterButtonWidth,
                            titleLabel: titleLabel)
    }

    private static func uiCategory(_ size: DynamicTypeSize) -> UIContentSizeCategory {
        switch size {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }

    private static func scaledFont(_ style: UIFont.TextStyle, weight: UIFont.Weight,
                                   trait: UITraitCollection) -> UIFont {
        let base = UIFont.preferredFont(
            forTextStyle: style,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let font = UIFont.systemFont(ofSize: base.pointSize, weight: weight)
        return UIFontMetrics(forTextStyle: style).scaledFont(for: font, compatibleWith: trait)
    }

    private static func monospacedFont(_ style: UIFont.TextStyle, weight: UIFont.Weight,
                                       trait: UITraitCollection) -> UIFont {
        let base = UIFont.preferredFont(
            forTextStyle: style,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let font = UIFont.monospacedDigitSystemFont(ofSize: base.pointSize, weight: weight)
        return UIFontMetrics(forTextStyle: style).scaledFont(for: font, compatibleWith: trait)
    }

    private static func textWidth(_ text: String, font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    // MARK: - Controls

    @ViewBuilder
    private func controlView(_ control: ReaderControl, frame: CGRect,
                             metrics: PanelMetrics) -> some View {
        switch control {
        case .close:
            iconButton("xmark", control: control) { onClose() }
        case .overview:
            iconButton("square.grid.3x3", control: control) {
                // OverviewView animates its own entrance (Reduce Motion aware).
                session.overviewPresented = true
            }
        case .spreadToggle:
            let on = session.prefs.landscapeSpread
            iconButton("book.pages", control: control, isOn: on) {
                session.setLandscapeSpread(!on)
            }
            .accessibilityValue(on ? "オン" : "オフ")
        case .offsetToggle:
            let on = session.spreadOffset == 1
            iconButton("book.closed", control: control, isOn: on) {
                session.toggleSpreadOffset()
            }
            .accessibilityValue(on ? "オン" : "オフ")
        case .external:
            ReaderExternalDisplayButton(standalone: false)
        case .settings:
            iconButton("textformat.size", control: control) {
                session.settingsPresented = true
            }
        case .previousChapter:
            chapterButton(control, frame: frame, metrics: metrics,
                          enabled: session.hasPreviousChapter) {
                session.goToPreviousChapter()
            }
        case .nextChapter:
            chapterButton(control, frame: frame, metrics: metrics,
                          enabled: session.hasNextChapter) {
                session.goToNextChapter()
            }
        case .slider:
            ReaderScrubber(session: session)
        case .counter:
            Text(session.counterText)
                .font(.footnote.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .accessibilityIdentifier(control.identifier)
        case .title:
            titleView(control, frame: frame, metrics: metrics)
        }
    }

    private func iconButton(_ systemName: String, control: ReaderControl,
                            isOn: Bool = false,
                            action: @escaping () -> Void) -> some View {
        ReaderChromeIconButton(systemName: systemName, label: control.label,
                               isOn: isOn, standalone: false, action: action)
            .accessibilityIdentifier(control.identifier)
    }

    private enum Pointing {
        case left, right

        var chevron: String {
            self == .left ? "chevron.left" : "chevron.right"
        }
    }

    private func pointing(for control: ReaderControl) -> Pointing {
        let rtl = session.prefs.direction == .rightToLeft
        switch control {
        case .nextChapter: return rtl ? .left : .right
        case .previousChapter: return rtl ? .right : .left
        default: return .left
        }
    }

    private func chapterButton(_ control: ReaderControl, frame: CGRect,
                               metrics: PanelMetrics, enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        let point = pointing(for: control)
        return Button(action: action) {
            Group {
                if metrics.arrowOnlyChapters {
                    Image(systemName: point.chevron)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    switch point {
                    case .left:
                        HStack(spacing: 3) {
                            Image(systemName: point.chevron)
                            Text(control.label)
                        }
                        .padding(.horizontal, 10)
                    case .right:
                        HStack(spacing: 3) {
                            Text(control.label)
                            Image(systemName: point.chevron)
                        }
                        .padding(.horizontal, 10)
                    }
                }
            }
            .font(.footnote.weight(.semibold))
            .frame(width: frame.width, height: frame.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        .disabled(!enabled)
        .accessibilityLabel(control.label)
        .accessibilityIdentifier(control.identifier)
    }

    @ViewBuilder
    private func titleView(_ control: ReaderControl, frame: CGRect,
                           metrics: PanelMetrics) -> some View {
        let chapter = session.chapterTitle ?? ""
        Group {
            if metrics.isLow {
                Text(chapter.isEmpty ? session.workTitle
                     : "\(session.workTitle)　\(chapter)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(session.workTitle)
                        .font(.subheadline.weight(.semibold))
                    if !chapter.isEmpty {
                        Text(chapter)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }
        }
        .frame(width: frame.width, height: frame.height, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(metrics.titleLabel)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(control.identifier)
    }
}

// MARK: - External display

/// Projection toggle for an attached display. The only chrome view that
/// observes `ExternalDisplayStore`, so availability changes re-render this
/// button alone instead of the whole reader. Visibility follows the old
/// reader's rule: shown while a display can present or is presenting, and
/// kept while the user has projection off so it can be turned back on.
struct ReaderExternalDisplayButton: View {
    /// Kept for call-site compatibility; the bottom panel uses the shared
    /// surface (`false`).
    var standalone: Bool = false

    @EnvironmentObject private var external: ExternalDisplayStore

    var body: some View {
        if external.accessoryAvailable || external.connected || !external.userEnabled {
            let projecting = external.connected && external.userEnabled
            ReaderChromeIconButton(
                systemName: projecting ? "tv.fill" : "tv",
                label: ReaderControl.external.label,
                isOn: external.userEnabled,
                standalone: standalone
            ) {
                external.userEnabled.toggle()
            }
            .accessibilityValue(external.userEnabled ? "オン" : "オフ")
            .accessibilityIdentifier(ReaderControl.external.identifier)
        }
    }
}

// MARK: - Shared chrome pieces

/// 44 pt icon button. `isOn` tints the glyph with the accent for toggles.
struct ReaderChromeIconButton: View {
    let systemName: String
    let label: String
    var isOn = false
    /// true → own glass circle; false → bare glyph for a shared surface.
    var standalone = true
    let action: () -> Void

    init(systemName: String, label: String, isOn: Bool = false,
         standalone: Bool = true, action: @escaping () -> Void) {
        self.systemName = systemName
        self.label = label
        self.isOn = isOn
        self.standalone = standalone
        self.action = action
    }

    var body: some View {
        let button = Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary))
        .accessibilityLabel(label)
        if standalone {
            button.readerChromeSurface(Circle(), interactive: true)
        } else {
            button
        }
    }
}

/// Groups neighbouring glass shapes so iOS 26 renders them as one glass
/// layer (shared sampling, morphing). `spacing` must not exceed the gap
/// the content lays its shapes out with: glass closer than that blends into
/// one blob, and these are separate controls. A plain passthrough before
/// iOS 26.
struct ReaderChromeGlassGroup<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}

/// Liquid Glass on iOS 26; a material before that. Both are tinted: that
/// keeps glyphs legible when a white page sits under a dark panel (and the
/// reverse on the white canvas), which bare glass or a bare ultra-thin
/// material does not (white glyphs on plain glass over a white page
/// measured about 2:1).
struct ReaderChromeSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var interactive = false

    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            let glass = Glass.regular.tint(
                colorScheme == .dark ? Color.black.opacity(0.45) : Color.white.opacity(0.45))
            content.glassEffect(interactive ? glass.interactive() : glass, in: shape)
        } else {
            let dark = colorScheme == .dark
            content
                .background {
                    shape.fill(.regularMaterial)
                    shape.fill(dark ? Color.black.opacity(0.22) : Color.white.opacity(0.3))
                }
                .overlay {
                    shape.strokeBorder(dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08),
                                       lineWidth: 0.5)
                }
        }
    }
}

extension View {
    func readerChromeSurface<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        modifier(ReaderChromeSurface(shape: shape, interactive: interactive))
    }
}
