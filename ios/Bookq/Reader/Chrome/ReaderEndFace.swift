import BookqCore
import SwiftUI

/// Slides the end face over the last spread the way the next page would
/// come, and back off it. Without the page animation it cuts, as a turn does.
struct ReaderEndLayer: View {
    let session: ReaderSession
    var slide = CloseSlide()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let slides = session.prefs.pageTurnAnimation && !reduceMotion
        let isMangaOrder = session.direction == .rightToLeft
        ZStack {
            ZStack {
                if let ending = session.ending {
                    ReaderEndFace(session: session, ending: ending)
                        .transition(slides ? .move(edge: isMangaOrder ? .leading : .trailing) : .identity)
                }
            }
            .animation(slides ? .smooth(duration: 0.3) : nil, value: session.endReached)
            .environment(\.colorScheme, session.chromeColorScheme)
            // It does not slide along: a finger would be measured against a
            // face that is still on its way, and tap in another zone. Nor does
            // it go with the face: of two overlapping taps the second would be
            // lost.
            ReaderEndElement(session: session, words: session.ending?.lines.joined(separator: "。"),
                             slide: slide)
                .ignoresSafeArea()
        }
    }
}

/// What is seen of the face after the last volume. `ReaderEndElement` lies
/// over it, and over the pager.
private struct ReaderEndFace: View {
    let session: ReaderSession
    let ending: ReadingOrder.Ending

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            words
                .frame(width: max(min(size.width - 48, 480), 0))
                // Above the middle: clear of the panel below, also on a low
                // screen, and of the 札 at the top.
                .position(x: size.width / 2, y: size.height * 0.4)
                .background(session.prefs.background.color(on: session.tone))
        }
        .accessibilityHidden(true)
        // On its way out it would swallow the taps meant for the page.
        .allowsHitTesting(false)
        .ignoresSafeArea()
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
}

/// What the face has for fingers and for VoiceOver. Without a face, `words` is
/// nil and nothing reaches it.
private struct ReaderEndElement: UIViewRepresentable {
    let session: ReaderSession
    let words: String?
    let slide: CloseSlide

    func makeUIView(context: Context) -> ElementView { ElementView(session: session, slide: slide) }

    func updateUIView(_ view: ElementView, context: Context) {
        view.session = session
        view.words = words
    }

    /// One element, turned from the way the pager is (`PagerScrollView`), down
    /// to three fingers going the same way. Its taps are counted as the
    /// pager's: of two drumming thumbs none may be missed, or the drumming
    /// would seem to pause (`ReaderEnd`).
    final class ElementView: UIView, UIGestureRecognizerDelegate {
        var session: ReaderSession
        private let slide: CloseSlide
        /// The finger takes the reader down.
        private var isClosing = false
        var words: String? {
            didSet {
                guard words != oldValue else { return }
                accessibilityLabel = words
                accessibilityIdentifier = words.map { _ in "readerEndFace" }
                isAccessibilityElement = words != nil
                guard (words == nil) != (oldValue == nil) else { return }
                UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
        }
        private let tapRecognizer = FingerTapRecognizer()
        private let panRecognizer = UIPanGestureRecognizer()
        private let pinchRecognizer = UIPinchGestureRecognizer()

        init(session: ReaderSession, slide: CloseSlide) {
            self.session = session
            self.slide = slide
            super.init(frame: .zero)
            tapRecognizer.onTap = { [weak self] in self?.tapped(landed: $0, lifted: $1) }
            panRecognizer.addTarget(self, action: #selector(dragged))
            panRecognizer.maximumNumberOfTouches = 1
            pinchRecognizer.addTarget(self, action: #selector(pinched))
            for recognizer in [tapRecognizer, panRecognizer, pinchRecognizer] {
                recognizer.delegate = self
                addGestureRecognizer(recognizer)
            }
            accessibilityTraits = [.staticText, .adjustable]
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "メニューの表示切替") { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let session = self?.session else { return false }
                        if !session.spentOnWaking() { session.toggleChrome() }
                        return true
                    }
                },
            ]
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        /// Only asked as a finger lands: one that was there before the face
        /// went stays to its end.
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            session.endReached && super.point(inside: point, with: event)
        }

        /// The zones of the page. The middle one shows the controls.
        private func tapped(landed: CGPoint, lifted: CGPoint) {
            // No other finger turns while one takes the reader down.
            guard !isClosing, !panRecognizer.isFlicked(along: \.x, byFingerAt: lifted, in: self) else { return }
            session.turn(tapIntent(frac: Double(landed.x / max(bounds.width, 1)),
                                   tapForwardLeft: session.prefs.tapForwardLeft, zoomed: false))
        }

        /// Down from the middle closes the book, as on a page. Any other way
        /// counts once the finger lifts.
        @objc private func dragged(_ pan: UIPanGestureRecognizer) {
            let moved = pan.translation(in: self), velocity = pan.velocity(in: self)
            switch pan.state {
            case .began:
                guard isClosing else { return }
                slide.begin()
                slide.follow(moved.y)
            case .changed:
                if isClosing { slide.follow(moved.y) }
            case .ended where !isClosing:
                released(moved, velocity: velocity)
            case .ended where CloseSwipe.closes(moved: moved, velocity: velocity, height: bounds.height):
                isClosing = false
                slide.leave(velocity: velocity.y, height: bounds.height)
            default:
                if isClosing { slide.putBack() }
                isClosing = false
            }
        }

        /// A pinch leads nowhere from here, but a finger of it that stays
        /// where it is does not tap, as on a page.
        @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
            if pinch.state == .began { tapRecognizer.pinchBegan() }
        }

        /// The pager's rule for a released swipe, with the face as the spread
        /// after the last one.
        private func released(_ moved: CGPoint, velocity: CGPoint) {
            guard abs(moved.x) > abs(moved.y) else { return }
            let strip = PagerStrip(count: 2, pitch: bounds.width, direction: session.direction)
            let start = strip.offsetX(of: 1), end = start - moved.x
            if strip.releaseLeavesBook(startOffsetX: start, offsetX: end, velocityX: -velocity.x) {
                session.turn(.next)
            } else if strip.releaseSpread(startOffsetX: start, offsetX: end,
                                          velocityX: -velocity.x) == 0 {
                session.turn(.previous)
            }
        }

        /// Which way the finger sets out is told here only: of a quick swipe
        /// `.began` knows neither the way nor the speed.
        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === panRecognizer else { return true }
            let moved = panRecognizer.translation(in: self), finger = panRecognizer.location(in: self)
            isClosing = CloseSwipe.begins(
                at: CGPoint(x: finger.x - moved.x, y: finger.y - moved.y), width: bounds.width,
                heading: moved == .zero ? panRecognizer.velocity(in: self) : moved)
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        /// VoiceOver's commands come without a touch (`WakingButton`).
        private func command(_ intent: TapIntent) {
            if !session.spentOnWaking() { session.turn(intent) }
        }

        override func accessibilityIncrement() { command(.next) }

        override func accessibilityDecrement() { command(.previous) }

        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            guard let intent = TapIntent(direction, in: session.direction) else { return false }
            command(intent)
            return true
        }

        override func accessibilityPerformEscape() -> Bool {
            command(.previous)
            return true
        }
    }
}
