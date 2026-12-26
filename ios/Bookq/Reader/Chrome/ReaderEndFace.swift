import BookqCore
import SwiftUI

/// Slides the end face over the last spread the way the next page would
/// come, and back off it. Without the page animation it cuts, as a turn does.
struct ReaderEndLayer: View {
    let session: ReaderSession

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let slides = session.prefs.pageTurnAnimation && !reduceMotion
        let isMangaOrder = session.prefs.direction == .rightToLeft
        ZStack {
            if let ending = session.ending {
                ReaderEndFace(session: session, ending: ending)
                    .transition(slides ? .move(edge: isMangaOrder ? .leading : .trailing) : .identity)
            }
        }
        .animation(slides ? .smooth(duration: 0.3) : nil, value: session.endReached)
        .environment(\.colorScheme, session.prefs.background.chromeColorScheme)
    }
}

/// The face after the last volume. It covers the pager and takes the same
/// taps and swipes.
private struct ReaderEndFace: View {
    let session: ReaderSession
    let ending: ReadingOrder.Ending

    var body: some View {
        ZStack {
            GeometryReader { proxy in
                let size = proxy.size
                words
                    .frame(width: max(min(size.width - 48, 480), 0))
                    // Above the middle: clear of the panel below, also on a
                    // low screen, and of the 札 at the top.
                    .position(x: size.width / 2, y: size.height * 0.4)
                    .background(session.prefs.background.color)
                    .contentShape(Rectangle())
                    .onTapGesture { tapped(at: $0.x / max(size.width, 1)) }
                    .gesture(DragGesture().onEnded { released($0, width: size.width) })
            }
            .accessibilityHidden(true)
            ReaderEndElement(session: session, words: ending.lines.joined(separator: "。"))
                .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .onAppear { AccessibilityNotification.ScreenChanged().post() }
        .onDisappear { AccessibilityNotification.ScreenChanged().post() }
    }

    private var words: some View {
        VStack(spacing: 10) {
            Text(ending.title)
                .font(.title3.weight(.bold))
            if let note = ending.note {
                Text(note)
                    .font(.subheadline)
            }
            Text(ending.hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(Color.primary)
        .multilineTextAlignment(.center)
        .lineLimit(3)
        // As the panel: larger text would run under it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// The zones of the page. The middle one shows the controls.
    private func tapped(at frac: CGFloat) {
        session.turn(tapIntent(frac: Double(frac), tapForwardLeft: session.prefs.tapForwardLeft,
                               zoomed: false))
    }

    /// The pager's rule for a released swipe, with the face as the spread
    /// after the last one.
    private func released(_ drag: DragGesture.Value, width: CGFloat) {
        guard abs(drag.translation.width) > abs(drag.translation.height) else { return }
        let strip = PagerStrip(count: 2, pitch: width, direction: session.prefs.direction)
        let start = strip.offsetX(of: 1), end = start - drag.translation.width
        if strip.releaseLeavesBook(startOffsetX: start, offsetX: end, velocityX: -drag.velocity.width) {
            session.turn(.next)
        } else if strip.releaseSpread(startOffsetX: start, offsetX: end,
                                      velocityX: -drag.velocity.width) == 0 {
            session.turn(.previous)
        }
    }
}

/// What VoiceOver has of the face: one element, turned from the way the pager
/// is (`PagerScrollView`), down to three fingers going the same way.
private struct ReaderEndElement: UIViewRepresentable {
    let session: ReaderSession
    let words: String

    func makeUIView(context: Context) -> ElementView { ElementView(session: session) }

    func updateUIView(_ view: ElementView, context: Context) {
        view.accessibilityLabel = words
    }

    final class ElementView: UIView {
        private let session: ReaderSession

        init(session: ReaderSession) {
            self.session = session
            super.init(frame: .zero)
            isAccessibilityElement = true
            accessibilityIdentifier = "readerEndFace"
            accessibilityTraits = [.staticText, .adjustable]
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "メニューの表示切替") { _ in
                    MainActor.assumeIsolated { session.toggleChrome() }
                    return true
                },
            ]
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func accessibilityIncrement() { session.turn(.next) }

        override func accessibilityDecrement() { session.turn(.previous) }

        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            guard let intent = TapIntent(direction, in: session.prefs.direction) else { return false }
            session.turn(intent)
            return true
        }
    }
}
