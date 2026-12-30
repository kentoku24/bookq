import BookqCore
import SwiftUI

/// 続きを読む — the first thing on the library root (spec 7.2): the
/// newest reading positions as cards showing the scene the reader stopped
/// at (`SceneStore`), one tap from that page. Finished chapters collapse
/// into a newer card of the same work; unfinished works always get their
/// own card. At most 12, never a hidden root and never a path the tree no
/// longer has.
struct ContinueShelf: View {
    @ObservedObject var library: LibraryStore
    /// The level's horizontal inset. The shelf is laid out edge to edge
    /// (its row scrolls under the screen edges); the heading and the
    /// first card line up with the grid below through this inset.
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
        /// By bytes: NFC and NFD spellings are two cards.
        var id: String { ServerPath.key(path) }
    }

    var body: some View {
        let items = Self.items(progress: progress, library: library,
                               visibility: visibility, isOnline: online.isOnline)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(title: "続きを読む")
                    .padding(.horizontal, sideInset)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(items) { card($0) }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .contentMargins(.horizontal, sideInset, for: .scrollContent)
                .scrollClipDisabled()
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("continueShelf")
        }
    }

    /// The picture of a card, 16:9. On a phone one card and the edge of the
    /// next fit the screen.
    static func cardSize(_ widthClass: UserInterfaceSizeClass?) -> CGSize {
        widthClass == .regular ? CGSize(width: 320, height: 180)
                               : CGSize(width: 260, height: 146.25)
    }

    /// Newest first. Only *finished* entries collapse into a newer card of
    /// the same work key — a series read volume after volume does not fill
    /// the shelf with its finished volumes, while unfinished works that
    /// merely share a parent folder (短編集/A, 短編集/B) all stay.
    static func items(progress: ReadingProgressStore, library: LibraryStore,
                      visibility: VisibilityStore, isOnline: Bool) -> [Item] {
        let gate = (!visibility.showAll && !visibility.failOpen(isOnline: isOnline))
            ? visibility : nil
        return select(progress.recentEntries,
                      include: { path in
                          knows(path, in: library)
                              && (gate?.isVisible(path) ?? true)
                      },
                      workKey: { library.workKey(for: $0) })
            .map { Item(path: $0.path, entry: $0.entry) }
    }

    /// The shelf's choice, newest first: entries that `include` accepts;
    /// a *finished* entry (`Entry.isFinished`, which counts the final
    /// two-page spread through `lastVisible`) folds into a newer card of
    /// the same work; at most `limit` cards.
    static func select(_ entries: [(path: String, entry: ReadingProgressStore.Entry)],
                       include: (String) -> Bool,
                       workKey: (String) -> String,
                       limit: Int = maxCards)
        -> [(path: String, entry: ReadingProgressStore.Entry)] {
        var seenWorks: ServerPathSet = []
        var out: [(path: String, entry: ReadingProgressStore.Entry)] = []
        for (path, entry) in entries {
            guard entry.total > 0, include(path) else { continue }
            let key = workKey(path)
            if entry.isFinished, seenWorks.contains(key) { continue }
            seenWorks.insert(key)
            out.append((path, entry))
            if out.count == limit { break }
        }
        return out
    }

    /// The library still has `path`. A damaged archive keeps the cards of
    /// its folders, which are gone from the tree.
    static func knows(_ path: String, in library: LibraryStore) -> Bool {
        library.node(at: path) != nil || library.isDamaged(path)
    }

    /// The card's last line: the page to resume on, or why there is none.
    static func detail(_ entry: ReadingProgressStore.Entry, isBroken: Bool) -> String {
        isBroken ? BrokenVolumes.notice : "p.\(resumePage(entry)) / \(entry.total)"
    }

    private static func resumePage(_ entry: ReadingProgressStore.Entry) -> Int {
        min(entry.page + 1, entry.total)
    }

    private func card(_ item: Item) -> some View {
        let names = WorkTitle.of(item.path, in: library)
        let node = library.node(at: item.path)
        let size = Self.cardSize(hSize)
        // The label names the page to resume on; the bar shows how far the
        // book was read. They differ on a final two-page spread (p.9 / 10,
        // full bar) — by design.
        let page = Self.resumePage(item.entry)
        let isBroken = library.isBroken(item.path)
        let fraction = item.entry.fraction
        let unavailable = library.tileUnavailable(path: item.path, episodeLike: true)
        let sourceID = "resume:\(item.path)"
        return Button {
            model.openWork(item.path, sourceID: sourceID)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Color.clear
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        SceneView(scenes: model.scenes,
                                  request: model.scenes.request(
                                      leaf: item.path, page: item.entry.page, node: node,
                                      size: size, scale: displayScale),
                                  coverURL: Self.coverURL(item.path, node: node, api: model.api,
                                                          widthClass: hSize, scale: displayScale))
                    }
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
                Text(Self.detail(item.entry, isBroken: isBroken))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.tertiaryText)
            }
            .frame(width: size.width, alignment: .leading)
            .saturation(unavailable ? 0 : 1)
            .opacity(unavailable ? 0.55 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([names.title, names.chapter].compactMap { $0 }.joined(separator: " "))
        .accessibilityValue(isBroken ? BrokenVolumes.notice
                                     : "\(page) ページ目 / \(item.entry.total)")
        .accessibilityHint(unavailable ? "ダウンロードしていないため、オフラインでは読めません" : "")
        .accessibilityIdentifier(sourceID)
    }

    /// The cover a card without a scene shows. The width is part of the URL,
    /// and so of the copy kept on the device: the one a card asked for itself
    /// is found first, one of another width stands in for it.
    static func coverURL(_ path: String, node: TreeNode?, api: BookqAPI?,
                         widthClass: UserInterfaceSizeClass?, scale: CGFloat) -> URL? {
        guard let api, let node else { return nil }
        let thumb = node.thumb.flatMap { $0.isEmpty ? nil : $0 }
            ?? node.children?.first(where: \.isImage)?.name
        guard let thumb else { return nil }
        return api.thumbURL(folder: path, name: thumb,
                            w: ThumbWidth.bucket(points: widthClass == .regular ? 168 : 136,
                                                 scale: scale))
    }
}
