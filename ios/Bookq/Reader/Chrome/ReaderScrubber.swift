import BookqCore
import SwiftUI

/// Chapter-local page scrubber (spec 2026-12-15 §6.4). The value is the
/// session's chapter slider (`sliderValue` in `0...sliderMax`, one step per
/// spread inside the current chapter).
///
/// Deliberate differences from a stock `Slider`:
/// - Only the knob drags. A touch anywhere on the track used to jump the
///   book there, which a thumb resting on the panel did by accident.
/// - Nothing moves until release: the drag previews the target in a bubble
///   (thumbnail + page number) and commits ONCE via `session.scrub(to:)`,
///   instead of paging through every intermediate spread.
/// - Direction follows the book: in manga order the chapter starts at the
///   RIGHT end.
struct ReaderScrubber: View {
    let session: ReaderSession

    init(session: ReaderSession) {
        self.session = session
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(Vigil.self) private var vigil: Vigil?
    /// Value under the finger; nil when idle. GestureState so a cancelled
    /// drag (system interruption) cannot leave a stale bubble behind.
    @GestureState private var dragValue: Int? = nil

    /// Knob hit area — and the inset of both track ends, so the knob's
    /// touch target never hangs off the panel.
    private static let hitSize: CGFloat = 44
    private static let knobSize: CGFloat = 22
    private static let trackThickness: CGFloat = 4
    private static let coordinateSpaceName = "ReaderScrubberTrack"

    var body: some View {
        if session.sliderMax > 0 {
            scrubber
        }
    }

    private var maxValue: Int { max(session.sliderMax, 1) }

    private var scrubber: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let span = max(size.width - Self.hitSize, 1)
            let shown = min(max(dragValue ?? session.sliderValue, 0), maxValue)
            let knobAt = along(progress: CGFloat(shown) / CGFloat(maxValue), span: span)
            let startAt = along(progress: 0, span: span)
            let endAt = along(progress: 1, span: span)
            ZStack {
                Capsule()
                    .fill(Color.primary.opacity(0.2))
                    .frame(width: abs(endAt - startAt), height: Self.trackThickness)
                    .position(x: (startAt + endAt) / 2, y: size.height / 2)
                // Read part of the chapter: from its start to the knob.
                Capsule()
                    .fill(Color.primary)
                    .frame(width: abs(knobAt - startAt), height: Self.trackThickness)
                    .position(x: (startAt + knobAt) / 2, y: size.height / 2)
                knob(span: span)
                    .position(x: knobAt, y: size.height / 2)
                if let dragValue {
                    let bubble = ReaderScrubberBubble(session: session, value: dragValue)
                    bubble
                        .position(bubbleCenter(knobAt: knobAt, bubble: bubble.size, track: size))
                        .transition(.opacity)
                }
            }
            .coordinateSpace(.named(Self.coordinateSpaceName))
        }
        .frame(height: Self.hitSize)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: dragValue == nil)
        .sensoryFeedback(.selection, trigger: dragValue) { old, new in
            session.prefs.haptics && old != nil && new != nil && old != new
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(session.sliderValue) },
                                  set: { commit(Int($0.rounded())) }).wakingFirst(vigil),
                   in: 0...Double(maxValue), step: 1) {
                Text(ReaderControl.scrubber.label)
            }
            .accessibilityValue(accessibilityValueText)
            .accessibilityIdentifier(ReaderControl.scrubber.identifier)
        }
    }

    // MARK: - Knob and drag

    private func knob(span: CGFloat) -> some View {
        let active = dragValue != nil
        return Circle()
            .fill(Color.white)
            .overlay { Circle().strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            .frame(width: Self.knobSize, height: Self.knobSize)
            .scaleEffect(active && !reduceMotion ? 1.2 : 1)
            .frame(width: Self.hitSize, height: Self.hitSize)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0,
                            coordinateSpace: .named(Self.coordinateSpaceName))
                    .updating($dragValue) { g, state, _ in
                        state = value(forTranslation: g.translation, span: span)
                    }
                    .onEnded { g in
                        commit(value(forTranslation: g.translation, span: span))
                    }
            )
    }

    /// Slider value for a drag that started on the knob at the current
    /// session value. Measured in the track's own (stationary) coordinate
    /// space, so the moving knob never feeds back into its own drag.
    private func value(forTranslation t: CGSize, span: CGFloat) -> Int {
        let origin = CGFloat(min(max(session.sliderValue, 0), maxValue)) / CGFloat(maxValue)
        // RTL: dragging LEFT advances into the chapter.
        let sign: CGFloat = isRTL ? -1 : 1
        let progress = min(max(origin + sign * t.width / span, 0), 1)
        return Int((progress * CGFloat(maxValue)).rounded())
    }

    private func commit(_ value: Int) {
        let clamped = min(max(value, 0), maxValue)
        guard clamped != session.sliderValue else { return }
        session.scrub(to: clamped)
    }

    // MARK: - Bubble

    /// Above the knob. Clamped along the track so it never leaves the
    /// panel's span.
    private func bubbleCenter(knobAt: CGFloat, bubble: CGSize, track: CGSize) -> CGPoint {
        let half = bubble.width / 2
        let x = track.width > bubble.width ? min(max(knobAt, half), track.width - half) : track.width / 2
        return CGPoint(x: x, y: -bubble.height / 2 - 6)
    }

    // MARK: - Accessibility

    /// "N ページ目 / M", chapter-local like the counter.
    private var accessibilityValueText: String {
        guard let work = session.work else { return "" }
        let n = session.chapterLocalPageNumber(ofPage: session.currentIdx)
        let ci = work.chapterInfo(at: session.currentIdx).chapterIdx
        let total = work.chapters.indices.contains(ci) ? work.chapters[ci].images.count : work.realCount
        return "\(n) ページ目 / \(total)"
    }

    // MARK: - Geometry

    private var isRTL: Bool { session.prefs.direction == .rightToLeft }

    /// Coordinate along the track for a chapter progress (0 = start).
    private func along(progress: CGFloat, span: CGFloat) -> CGFloat {
        Self.hitSize / 2 + (isRTL ? 1 - progress : progress) * span
    }
}
