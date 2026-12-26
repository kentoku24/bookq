import BookqCore
import SwiftUI

/// 見開きの組み: how the pages on screen could belong together, as pictures.
/// Touch the one that is right. Below them, once something in the volume was
/// corrected, the way back to the pairs the app chose.
struct ReaderPairsDrawer: View {
    let session: ReaderSession
    let low: Bool

    @Environment(\.displayScale) private var displayScale

    private static let spacing: CGFloat = 4

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ForEach(session.pairChoices) { choice in
                    Button { session.choosePair(choice) } label: { picture(of: choice) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(choice.label)
                        .accessibilityAddTraits(choice.isCurrent ? .isSelected : [])
                }
            }
            .frame(height: ReaderDrawer.pairsHeight(low: low))
            if session.hasPairCorrections {
                Button("この巻の直しをすべて取り消す") { session.undoPairCorrections() }
                    .buttonStyle(.plain)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, minHeight: ReaderPanelLayout.target,
                           maxHeight: ReaderPanelLayout.target)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("readerPairsUndo")
            }
        }
    }

    private func picture(of choice: ReaderSession.PairChoice) -> some View {
        // Manga spreads put the first page on the right.
        let isReversed = session.prefs.direction == .rightToLeft
        let pages = isReversed ? choice.pages.reversed() : choice.pages
        let numbers = isReversed ? choice.numbers.reversed() : choice.numbers
        return VStack(spacing: Self.spacing) {
            GeometryReader { proxy in
                let gap = ReaderSession.pageGap(scale: displayScale)
                let ratios = pages.map(ratio(ofPage:))
                let fit = ReaderWork.spreadFit(ars: ratios, gap: gap, in: proxy.size)
                HStack(spacing: gap) {
                    ForEach(Array(zip(pages, ratios)), id: \.0) { page, ratio in
                        ReaderThumbnail(session: session, page: page, width: 200)
                            .frame(width: ratio * fit.height, height: fit.height)
                            .background(Theme.placeholder)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            Text(numbers.map(String.init).joined(separator: "・"))
                .font(.caption2.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
            Capsule()
                .fill(choice.isCurrent ? Theme.accent : .clear)
                .frame(width: 28, height: 2)
        }
        .padding(.top, Self.spacing)
        .frame(maxWidth: .infinity)
        .opacity(choice.isCurrent ? 1 : 0.75)
        .contentShape(Rectangle())
    }

    private func ratio(ofPage page: Int) -> CGFloat {
        let ratio = session.aspectRatio(ofPage: page)
        return ratio.isFinite && ratio > 0 ? ratio : ReaderSession.defaultAspectRatio
    }
}
