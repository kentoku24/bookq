import SwiftUI

/// Reader chrome: the one panel at the bottom of the screen
/// (`ReaderPanel`), floating over the UIKit pager.
///
/// Hidden chrome is not rendered at all — an opacity-0 control would still
/// `exist` for XCUITest and still be reachable by VoiceOver. Only the panel
/// is hit-testable; everything around it passes the touch through to the
/// pager below.
struct ReaderChrome: View {
    let session: ReaderSession
    let onClose: () -> Void

    init(session: ReaderSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = session.chromeVisible
        ZStack {
            if visible {
                ReaderPanel(session: session, onClose: onClose)
                    // Larger text would push the panel up over the page.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .transition(arrival)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.26),
                   value: visible)
        .environment(\.colorScheme, session.prefs.background.chromeColorScheme)
        .tint(Theme.accent)
    }

    /// Opacity plus a short drift from the bottom edge — enough to say
    /// "this came from the edge" without sweeping across the page.
    /// Reduce Motion keeps only the fade.
    private var arrival: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 14))
    }
}

/// Liquid Glass on iOS 26; a material before that. Both are tinted: that
/// keeps glyphs legible when a white page sits under a dark panel (and the
/// reverse on the white canvas), which bare glass or a bare ultra-thin
/// material does not (white glyphs on plain glass over a white page
/// measured about 2:1).
struct ReaderChromeSurface<S: InsettableShape>: ViewModifier {
    let shape: S

    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            let glass = Glass.regular.tint(
                colorScheme == .dark ? Color.black.opacity(0.45) : Color.white.opacity(0.45))
            content.glassEffect(glass, in: shape)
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
    func readerChromeSurface<S: InsettableShape>(_ shape: S) -> some View {
        modifier(ReaderChromeSurface(shape: shape))
    }
}
