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
///   RIGHT end. The vertical rail variant always starts at the top.
struct ReaderScrubber: View {
    let session: ReaderSession
    var axis: Axis = .horizontal

    init(session: ReaderSession, axis: Axis = .horizontal) {
        self.session = session
        self.axis = axis
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            let span = max(length(of: size) - Self.hitSize, 1)
            let shown = min(max(dragValue ?? session.sliderValue, 0), maxValue)
            let knobAt = along(progress: CGFloat(shown) / CGFloat(maxValue), span: span)
            let startAt = along(progress: 0, span: span)
            let endAt = along(progress: 1, span: span)
            ZStack {
                Capsule()
                    .fill(Color.primary.opacity(0.2))
                    .frame(width: extent(abs(endAt - startAt), size: size).width,
                           height: extent(abs(endAt - startAt), size: size).height)
                    .position(point((startAt + endAt) / 2, size: size))
                // Read part of the chapter: from its start to the knob.
                Capsule()
                    .fill(Color.primary)
                    .frame(width: extent(abs(knobAt - startAt), size: size).width,
                           height: extent(abs(knobAt - startAt), size: size).height)
                    .position(point((startAt + knobAt) / 2, size: size))
                knob(span: span)
                    .position(point(knobAt, size: size))
                if let dragValue {
                    let bubble = ReaderScrubberBubble(session: session, value: dragValue)
                    bubble
                        .position(bubbleCenter(knobAt: knobAt, bubble: bubble.size, track: size))
                        .transition(.opacity)
                }
            }
            .coordinateSpace(.named(Self.coordinateSpaceName))
        }
        .frame(width: axis == .vertical ? Self.hitSize : nil,
               height: axis == .horizontal ? Self.hitSize : nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: dragValue == nil)
        .sensoryFeedback(.selection, trigger: dragValue) { old, new in
            session.prefs.haptics && old != nil && new != nil && old != new
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(session.sliderValue) },
                                  set: { commit(Int($0.rounded())) }),
                   in: 0...Double(maxValue), step: 1) {
                Text("ページ位置")
            }
            .accessibilityValue(accessibilityValueText)
            .accessibilityIdentifier("readerSlider")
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
        let travel = axis == .horizontal ? t.width : t.height
        // RTL: dragging LEFT advances into the chapter.
        let sign: CGFloat = axis == .horizontal && isRTL ? -1 : 1
        let progress = min(max(origin + sign * travel / span, 0), 1)
        return Int((progress * CGFloat(maxValue)).rounded())
    }

    private func commit(_ value: Int) {
        let clamped = min(max(value, 0), maxValue)
        guard clamped != session.sliderValue else { return }
        session.scrub(to: clamped)
    }

    // MARK: - Bubble

    /// Above the knob on the horizontal track; to the left of it on the
    /// right-hand rail. Clamped along the track so it never leaves the
    /// panel's span.
    private func bubbleCenter(knobAt: CGFloat, bubble: CGSize, track: CGSize) -> CGPoint {
        switch axis {
        case .horizontal:
            let half = bubble.width / 2
            let x = track.width > bubble.width ? min(max(knobAt, half), track.width - half) : track.width / 2
            return CGPoint(x: x, y: -bubble.height / 2 - 6)
        case .vertical:
            let half = bubble.height / 2
            let y = track.height > bubble.height ? min(max(knobAt, half), track.height - half) : track.height / 2
            // Clear of the rail's glass: inside a GlassEffectContainer,
            // shapes closer than its spacing blend together.
            return CGPoint(x: -bubble.width / 2 - 16, y: y)
        }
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

    private func length(of size: CGSize) -> CGFloat {
        axis == .horizontal ? size.width : size.height
    }

    /// Coordinate along the axis for a chapter progress (0 = start).
    private func along(progress: CGFloat, span: CGFloat) -> CGFloat {
        let p = axis == .horizontal && isRTL ? 1 - progress : progress
        return Self.hitSize / 2 + p * span
    }

    private func point(_ along: CGFloat, size: CGSize) -> CGPoint {
        axis == .horizontal
            ? CGPoint(x: along, y: size.height / 2)
            : CGPoint(x: size.width / 2, y: along)
    }

    /// A track segment of `length` along the axis, `trackThickness` across.
    private func extent(_ length: CGFloat, size: CGSize) -> CGSize {
        axis == .horizontal
            ? CGSize(width: length, height: Self.trackThickness)
            : CGSize(width: Self.trackThickness, height: length)
    }
}
