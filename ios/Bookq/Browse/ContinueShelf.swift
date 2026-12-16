import BookqCore
import SwiftUI

/// 続きを読む — the first thing on the library root (spec 7.2): the
/// newest reading positions as large-cover cards, one tap from the page
/// the reader left. Finished chapters collapse into a newer card of the
/// same work; unfinished works always get their own card. At most 12,
/// never a hidden root and never a path the tree no longer has.
struct ContinueShelf: View {
    @ObservedObject var library: LibraryStore
    /// The level's horizontal inset — the shelf scrolls edge to edge but
    /// its first card lines up with the grid below.
    var sideInset: CGFloat = 16

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.displayScale) private var displayScale

    static let maxCards = 12

    struct Item: Identifiable {
        let path: String
        let entry: ReadingProgressStore.Entry
        var id: String { path }
    }

    var body: some View {
        let items = shelfItems
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "続きを読む")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(items) { card($0) }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .contentMargins(.horizontal, sideInset, for: .scrollContent)
                .padding(.horizontal, -sideInset)
                .scrollClipDisabled()
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("continueShelf")
        }
    }

    private var cardWidth: CGFloat { hSize == .regular ? 168 : 136 }

    /// Newest first. Only *finished* entries collapse into a newer card of
    /// the same work key — a series read volume after volume does not fill
    /// the shelf with its finished volumes, while unfinished works that
    /// merely share a parent folder (短編集/A, 短編集/B) all stay.
    private var shelfItems: [Item] {
        let gate = (!visibility.showAll && !visibility.failOpen(isOnline: online.isOnline))
            ? visibility : nil
        var seenWorks: Set<String> = []
        var out: [Item] = []
        for (path, entry) in progress.recentEntries {
            guard entry.total > 0, library.node(at: path) != nil else { continue }
            if let gate, !gate.isVisible(path) { continue }
            let key = library.workKey(for: path)
            // Spread mode saves a spread's *first* page, so a chapter read
            // to its final two-page spread is stored one page short of the
            // end — still finished.
            let finished = entry.page + 2 >= entry.total
            if finished, seenWorks.contains(key) { continue }
            seenWorks.insert(key)
            out.append(Item(path: path, entry: entry))
            if out.count == Self.maxCards { break }
        }
        return out
    }

    private func card(_ item: Item) -> some View {
        let names = WorkTitle.of(item.path, in: library)
        let page = min(item.entry.page + 1, item.entry.total)
        let fraction = Double(page) / Double(max(item.entry.total, 1))
        let unavailable = library.tileUnavailable(path: item.path, episodeLike: true)
        let sourceID = "resume:\(item.path)"
        return Button {
            model.openWork(item.path, sourceID: sourceID)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Color.clear
                    .frame(width: cardWidth, height: cardWidth / Theme.coverAspect)
                    .overlay { RemoteImageView(url: coverURL(item.path), contentMode: .fill) }
                    .overlay(alignment: .bottom) { CoverProgressBar(fraction: fraction, height: 4) }
                    .clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner))
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.coverCorner)
                            .strokeBorder(Theme.hairline, lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                    .readerZoomSource(sourceID)
                    .padding(.bottom, 4)
                Text(names.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let chapter = names.chapter {
                    Text(chapter)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                Text("p.\(page) / \(item.entry.total)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.tertiaryText)
            }
            .frame(width: cardWidth, alignment: .leading)
            .saturation(unavailable ? 0 : 1)
            .opacity(unavailable ? 0.55 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([names.title, names.chapter].compactMap { $0 }.joined(separator: " "))
        .accessibilityValue("\(page) ページ目 / \(item.entry.total)")
        .accessibilityIdentifier(sourceID)
    }

    private func coverURL(_ path: String) -> URL? {
        guard let api = model.api,
              let node = library.node(at: path) else { return nil }
        let thumb = node.thumb.flatMap { $0.isEmpty ? nil : $0 }
            ?? node.children?.first(where: \.isImage)?.name
        guard let thumb else { return nil }
        return api.thumbURL(folder: path, name: thumb,
                            w: ThumbWidth.bucket(points: cardWidth, scale: displayScale))
    }
}
