import BookqCore
import SwiftUI

/// Reader chrome (spec 2026-12-15 §6.4): floating controls over the UIKit
/// pager. Portrait gets a top bar (close / title / overview / settings) and
/// a bottom panel (counter, chapter scrubber, chapter jumps); landscape
/// moves everything to side rails so the spread keeps the full height.
///
/// Hidden chrome is not rendered at all — an opacity-0 control would still
/// `exist` for XCUITest and still be reachable by VoiceOver. Only the
/// controls themselves are hit-testable; every transparent gap passes the
/// touch through to the pager below.
struct ReaderChrome: View {
    let session: ReaderSession
    let onClose: () -> Void

    init(session: ReaderSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = session.presentedChromeVisible
        let landscape = session.isLandscape
        // One `if` per inserted piece: each one slides from its own edge.
        ZStack {
            if visible && !landscape {
                topBar
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(slide(from: .top))
            }
            // Nothing to count or scrub before the work has loaded; the
            // top bar (✕) is what a loading or failed reader needs.
            if visible && !landscape && session.work != nil {
                bottomPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(slide(from: .bottom))
            }
            if visible && landscape {
                railScrim(.leading)
                    .transition(.opacity)
            }
            if visible && landscape {
                railScrim(.trailing)
                    .transition(.opacity)
            }
            if visible && landscape {
                leftRail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .transition(slide(from: .leading))
            }
            if visible && landscape {
                rightRail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(slide(from: .trailing))
            }
        }
        // Reveal slides in; hiding is instant so removing the glass views
        // never animates under a page turn (the turn's spring must own the
        // only motion on screen, and a transition here dropped frames).
        .animation(visible ? (reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.26)) : nil,
                   value: visible)
        .environment(\.colorScheme, session.prefs.background.chromeColorScheme)
        .tint(Theme.accent)
    }

    /// Opacity plus a short drift from the owning edge — enough to say
    /// "this came from the edge" without sweeping across the page.
    /// Reduce Motion keeps only the fade.
    private func slide(from edge: Edge) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        let d: CGFloat = 14
        let offset: CGSize
        switch edge {
        case .top: offset = CGSize(width: 0, height: -d)
        case .bottom: offset = CGSize(width: 0, height: d)
        case .leading: offset = CGSize(width: -d, height: 0)
        case .trailing: offset = CGSize(width: d, height: 0)
        }
        return .opacity.combined(with: .offset(offset))
    }

    /// The overview needs pages; the engine's G key applies the same gate.
    private var isReady: Bool {
        session.loadState == .ready
    }

    private var isMultiChapter: Bool {
        (session.work?.chapters.count ?? 0) > 1
    }

    private var isRTL: Bool {
        session.prefs.direction == .rightToLeft
    }

    // MARK: - Portrait

    private static let barSpacing: CGFloat = 8
    private static let railSpacing: CGFloat = 10

    private var topBar: some View {
        ReaderChromeGlassGroup(spacing: Self.barSpacing) {
            HStack(spacing: Self.barSpacing) {
                closeButton
                titleCapsule
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    ReaderExternalDisplayButton(standalone: false)
                    if isReady { overviewButton(standalone: false) }
                    settingsButton(standalone: false)
                }
                .padding(.horizontal, 2)
                .readerChromeSurface(Capsule(), interactive: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    /// Work name over the chapter name, leading-aligned next to ✕ the way
    /// a navigation bar title sits beside its back button.
    @ViewBuilder
    private var titleCapsule: some View {
        if !session.workTitle.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text(session.workTitle)
                    .font(.subheadline.weight(.semibold))
                if let chapter = session.chapterTitle, !chapter.isEmpty {
                    Text(chapter)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .frame(minHeight: 44)
            .readerChromeSurface(Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }

    private var bottomPanel: some View {
        VStack(spacing: 2) {
            HStack(spacing: 4) {
                if isMultiChapter {
                    // The chapter that comes next sits on the side the
                    // book advances toward (left in manga), matching the
                    // scrubber whose chapter end is on that side too.
                    if isRTL { nextChapterButton(pointing: .left) } else { previousChapterButton(pointing: .left) }
                }
                Spacer(minLength: 0)
                counter(font: .footnote)
                Spacer(minLength: 0)
                if isMultiChapter {
                    if isRTL { previousChapterButton(pointing: .right) } else { nextChapterButton(pointing: .right) }
                }
            }
            .frame(minHeight: 44)
            ReaderScrubber(session: session, axis: .horizontal)
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 4)
        .frame(maxWidth: 640)
        .readerChromeSurface(RoundedRectangle(cornerRadius: 26, style: .continuous))
        // A near-miss on the panel must not fall through and turn a page.
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    // MARK: - Landscape

    /// Left rail: what changes how the book is laid out.
    private var leftRail: some View {
        ReaderChromeGlassGroup(spacing: Self.railSpacing) {
            VStack(spacing: Self.railSpacing) {
                closeButton
                spreadToggle
                if session.pageMode == .spread {
                    offsetToggle
                }
                ReaderExternalDisplayButton(standalone: true)
            }
        }
        .padding(.leading, 8)
        .padding(.vertical, 8)
    }

    /// Right rail: where you are and how to move — counter, overview,
    /// settings, then the chapter scrubber taking the remaining height
    /// (top = chapter start).
    private var rightRail: some View {
        ReaderChromeGlassGroup(spacing: Self.railSpacing) {
            VStack(spacing: Self.railSpacing) {
                if !session.counterText.isEmpty {
                    counter(font: .caption)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, minHeight: 32)
                        .readerChromeSurface(Capsule())
                }
                if isReady { overviewButton(standalone: true) }
                settingsButton(standalone: true)
                if session.sliderMax > 0 || railChapterButtons {
                    VStack(spacing: 0) {
                        if railChapterButtons { previousChapterButton(pointing: .up) }
                        if session.sliderMax > 0 {
                            ReaderScrubber(session: session, axis: .vertical)
                                .frame(maxHeight: .infinity)
                        } else {
                            Spacer(minLength: 0)
                        }
                        if railChapterButtons { nextChapterButton(pointing: .down) }
                    }
                    .padding(.vertical, 6)
                    .frame(width: 44)
                    .readerChromeSurface(Capsule())
                    .contentShape(Capsule())
                } else {
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.trailing, 8)
        .padding(.vertical, 8)
    }

    /// Chapter jumps bracket the rail scrubber (▲ previous at its start,
    /// ▼ next at its end) only where the rail is tall enough: on a phone
    /// in landscape they would leave the scrubber too short to aim with,
    /// and the overview covers chapter jumps there.
    private var railChapterButtons: Bool {
        isMultiChapter && session.viewport.height >= 560
    }

    /// Soft fade from the screen edge behind a rail (#479): a wide spread
    /// reaches under the rails, and the fade keeps the controls legible
    /// over busy art. Never hit-testable — margin taps still turn pages.
    private func railScrim(_ edge: HorizontalEdge) -> some View {
        let tone = session.prefs.background.scrimColor
        let colors = edge == .leading
            ? [tone.opacity(0.45), tone.opacity(0)]
            : [tone.opacity(0), tone.opacity(0.45)]
        return LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
            .frame(width: 120)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: edge == .leading ? .leading : .trailing)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: - Controls

    private var closeButton: some View {
        ReaderChromeIconButton(systemName: "xmark", label: "閉じる", action: onClose)
            .accessibilityIdentifier("readerClose")
    }

    private func overviewButton(standalone: Bool) -> some View {
        ReaderChromeIconButton(systemName: "square.grid.3x3", label: "ページ一覧",
                               standalone: standalone) {
            // OverviewView animates its own entrance (Reduce Motion aware).
            session.overviewPresented = true
        }
        .accessibilityIdentifier("readerOverviewBtn")
    }

    private func settingsButton(standalone: Bool) -> some View {
        ReaderChromeIconButton(systemName: "textformat.size", label: "読書設定",
                               standalone: standalone) {
            session.settingsPresented = true
        }
        .accessibilityIdentifier("readerSettingsBtn")
    }

    private var spreadToggle: some View {
        let on = session.prefs.landscapeSpread
        // Constant glyph; the accent tint carries the on/off state.
        return ReaderChromeIconButton(systemName: "book.pages", label: "見開き表示", isOn: on) {
            session.setLandscapeSpread(!on)
        }
        .accessibilityValue(on ? "オン" : "オフ")
        .accessibilityIdentifier("readerSpreadToggle")
    }

    /// Cover-solo pairing (web `o=1`): shifts the pairing by one page so a
    /// two-page illustration that straddles the default pairs lines up.
    private var offsetToggle: some View {
        let on = session.spreadOffset == 1
        return ReaderChromeIconButton(systemName: "book.closed", label: "表紙を単独で表示",
                                      isOn: on) {
            session.toggleSpreadOffset()
        }
        .accessibilityValue(on ? "オン" : "オフ")
        .accessibilityIdentifier("readerOffsetToggle")
    }

    /// `N / M` exactly as the session formats it — UI tests compare the
    /// label verbatim, so no accessibility label override here.
    private func counter(font: Font) -> some View {
        Text(session.counterText)
            .font(font.monospacedDigit().weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .accessibilityIdentifier("readerCounter")
    }

    private enum Pointing { case left, right, up, down }

    private func chevron(_ p: Pointing) -> String {
        switch p {
        case .left: return "chevron.left"
        case .right: return "chevron.right"
        case .up: return "chevron.up"
        case .down: return "chevron.down"
        }
    }

    private func previousChapterButton(pointing: Pointing) -> some View {
        chapterButton(title: "前の章", pointing: pointing,
                      enabled: session.hasPreviousChapter) {
            session.goToPreviousChapter()
        }
        .accessibilityIdentifier("readerPrevChapterBtn")
    }

    private func nextChapterButton(pointing: Pointing) -> some View {
        chapterButton(title: "次の章", pointing: pointing,
                      enabled: session.hasNextChapter) {
            session.goToNextChapter()
        }
        .accessibilityIdentifier("readerNextChapterBtn")
    }

    /// Text + chevron in portrait; chevron only on the narrow rail.
    private func chapterButton(title: String, pointing: Pointing, enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                switch pointing {
                case .left:
                    HStack(spacing: 3) { Image(systemName: chevron(pointing)); Text(title) }
                        .padding(.horizontal, 10)
                case .right:
                    HStack(spacing: 3) { Text(title); Image(systemName: chevron(pointing)) }
                        .padding(.horizontal, 10)
                case .up, .down:
                    Image(systemName: chevron(pointing))
                        .frame(width: 44)
                }
            }
            .font(.footnote.weight(.semibold))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
        .disabled(!enabled)
        .accessibilityLabel(title)
    }
}

// MARK: - External display

/// Projection toggle for an attached display. The only chrome view that
/// observes `ExternalDisplayStore`, so availability changes re-render this
/// button alone instead of the whole reader. Visibility follows the old
/// reader's rule: shown while a display can present or is presenting, and
/// kept while the user has projection off so it can be turned back on.
struct ReaderExternalDisplayButton: View {
    /// true → its own glass circle (rail); false → bare glyph inside a
    /// shared capsule (portrait top bar).
    var standalone: Bool

    @EnvironmentObject private var external: ExternalDisplayStore

    var body: some View {
        if external.accessoryAvailable || external.connected || !external.userEnabled {
            let projecting = external.connected && external.userEnabled
            ReaderChromeIconButton(
                systemName: projecting ? "tv.fill" : "tv",
                label: "外部ディスプレイに表示",
                isOn: external.userEnabled,
                standalone: standalone
            ) {
                external.userEnabled.toggle()
            }
            .accessibilityValue(external.userEnabled ? "オン" : "オフ")
            .accessibilityIdentifier("readerExternalBtn")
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
/// the content lays its shapes out with: glass closer than it blends into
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
