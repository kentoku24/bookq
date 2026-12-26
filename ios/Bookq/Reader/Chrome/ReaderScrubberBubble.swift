import BookqCore
import SwiftUI

/// What a scrubber drag previews: the pages `value` would land on, and
/// their numbers. A view of its own because the scrubber only shows it
/// under a moving finger.
struct ReaderScrubberBubble: View {
    let session: ReaderSession
    /// Scrubber value (`ReaderSession.sliderValue`).
    let value: Int

    private static let thumbHeight: CGFloat = 116

    var body: some View {
        let ps = pages
        // Manga spreads put the first page on the right.
        let ordered = session.prefs.direction == .rightToLeft ? Array(ps.reversed()) : ps
        return VStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(ordered, id: \.self) { page in
                    ReaderThumbnail(session: session, page: page, width: 200)
                        .frame(width: thumbWidth(page), height: Self.thumbHeight)
                        .background(Theme.placeholder)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            Text(pageLabel(ps))
                .font(.footnote.monospacedDigit().weight(.semibold))
                .lineLimit(1)
        }
        .padding(8)
        .readerChromeSurface(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Room it takes, for the scrubber to place it.
    var size: CGSize {
        let ps = pages
        let thumbs = ps.reduce(0) { $0 + thumbWidth($1) } + CGFloat(max(ps.count - 1, 0)) * 2
        let width = max(thumbs, 72) + 16
        return CGSize(width: width, height: Self.thumbHeight + 44)
    }

    /// Pages of the spread the value lands on (1–2, reading order).
    private var pages: [Int] {
        guard let first = session.pageIndex(forSliderValue: value) else { return [] }
        guard let work = session.work else { return [first] }
        let s = work.spreadOf(first)
        guard work.spreads.indices.contains(s), work.spreads[s].contains(first) else { return [first] }
        return work.spreads[s]
    }

    private func thumbWidth(_ page: Int) -> CGFloat {
        let ar = session.aspectRatio(ofPage: page)
        let safe = ar.isFinite && ar > 0 ? ar : 0.7
        return min(max(Self.thumbHeight * safe, 56), 180)
    }

    /// "p.12", or "p.12–13" for a two-page spread.
    private func pageLabel(_ ps: [Int]) -> String {
        guard let first = ps.first else { return "" }
        let a = session.chapterLocalPageNumber(ofPage: first)
        guard ps.count > 1, let last = ps.last else { return "p.\(a)" }
        return "p.\(a)–\(session.chapterLocalPageNumber(ofPage: last))"
    }
}
