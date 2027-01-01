import SwiftUI

/// How far down a finger has taken the whole reader to close it
/// (`CloseSwipe`), with the shelf showing behind. Fed by the pager and by the
/// end face; only `CloseSlideModifier` reads it, so following the finger
/// evaluates nothing else of the reader.
@MainActor
@Observable
final class CloseSlide {
    private(set) var offset: CGFloat = 0
    /// Let go for good: no finger counts any more.
    private(set) var isLeaving = false
    @ObservationIgnored private var isHeld = false

    /// The shelf is about to be seen.
    @ObservationIgnored var onUncover: () -> Void = {}
    /// The reader lies over it again.
    @ObservationIgnored var onCover: () -> Void = {}
    /// The reader has left the screen.
    @ObservationIgnored var onGone: () -> Void = {}
    @ObservationIgnored var isReduceMotionEnabled: () -> Bool = { UIAccessibility.isReduceMotionEnabled }

    func begin() {
        guard !isLeaving else { return }
        isHeld = true
        onUncover()
    }

    func follow(_ y: CGFloat) {
        guard !isLeaving else { return }
        offset = max(y, 0)
    }

    /// Let go too early: back to where it was.
    func putBack() {
        guard !isLeaving, isHeld else { return }
        isHeld = false
        guard offset != 0, !isReduceMotionEnabled() else {
            offset = 0
            return onCover()
        }
        withAnimation(.smooth(duration: 0.3)) {
            offset = 0
        } completion: {
            // Not when the next finger has it already.
            if !self.isHeld { self.onCover() }
        }
    }

    /// Out over the lower edge of a screen of `height`, as fast as the finger
    /// let go (`velocity`, pt/s).
    func leave(velocity: CGFloat, height: CGFloat) {
        guard !isLeaving else { return }
        isLeaving = true
        let rest = height - offset
        guard rest > 0, !isReduceMotionEnabled() else { return onGone() }
        withAnimation(.interpolatingSpring(duration: 0.3, bounce: 0,
                                           initialVelocity: max(velocity, 0) / rest),
                      completionCriteria: .logicallyComplete) {
            offset = height
        } completion: {
            self.onGone()
        }
    }
}

/// Moves what it is applied to, without laying it out anew.
struct CloseSlideModifier: ViewModifier {
    let slide: CloseSlide

    func body(content: Content) -> some View {
        let offset = slide.offset
        content
            .visualEffect { view, _ in view.offset(y: offset) }
            .allowsHitTesting(!slide.isLeaving)
    }
}
