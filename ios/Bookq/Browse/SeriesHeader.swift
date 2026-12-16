import BookqCore
import SwiftUI

/// Series screen header (spec 7.3) — shown on a drilled level whose
/// direct children include works: a large cover, the title, the volume
/// or episode count, how many are finished, and ONE primary action that
/// resumes the volume in progress (or starts the first one).
struct SeriesHeader: View {
    let path: String
    /// Image-only folders directly under `path`, in display order.
    let works: [(path: String, node: TreeNode)]
    @ObservedObject var library: LibraryStore

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var displayScale

    private var coverWidth: CGFloat { hSize == .regular ? 168 : 120 }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        let names = BrowseModel.splitDisplayName(library.node(at: path)?.name
                                                 ?? WorkTitle.lastComponent(path))
        let read = finishedCount
        layout {
            cover
            VStack(alignment: .leading, spacing: 8) {
                if let parent = names.parent {
                    Text(parent)
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                Text(names.leaf)
                    .font(.title2.weight(.bold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(countLabel)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(read), total: Double(max(works.count, 1)))
                        .tint(Theme.accent)
                    Text("読了 \(read) / \(works.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.tertiaryText)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("読了 \(read) / \(works.count)")
                primaryButton
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.hairline)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("seriesHeader")
    }

    // MARK: - Cover

    private var cover: some View {
        Color.clear
            .frame(width: coverWidth, height: coverWidth / Theme.coverAspect)
            .overlay { RemoteImageView(url: coverURL, contentMode: .fill) }
            .clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.coverCorner)
                    .strokeBorder(Theme.hairline, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.4), radius: 10, y: 5)
            .readerZoomSource("series:\(path)")
            .accessibilityHidden(true)
    }

    /// The level's own cover (first image depth-first), else the first
    /// work's.
    private var coverURL: URL? {
        guard let api = model.api else { return nil }
        let w = ThumbWidth.bucket(points: coverWidth, scale: displayScale)
        if let thumb = library.node(at: path)?.thumb, !thumb.isEmpty {
            return api.thumbURL(folder: path, name: thumb, w: w)
        }
        guard let first = works.first,
              let thumb = first.node.thumb ?? first.node.children?.first(where: \.isImage)?.name
        else { return nil }
        return api.thumbURL(folder: first.path, name: thumb, w: w)
    }

    // MARK: - Counts

    /// "全 N 話" for episode folders (話 / ch / ep / episode / chapter
    /// names), "N 冊" for volumes.
    private var countLabel: String {
        Self.isEpisodic(works.map { $0.node.name })
            ? "全 \(works.count) 話" : "\(works.count) 冊"
    }

    static func isEpisodic(_ names: [String]) -> Bool {
        names.contains { name in
            let leaf = BrowseModel.splitDisplayName(name).leaf.lowercased()
            if leaf.contains("話") { return true }
            return ["ch", "ep", "episode", "chapter"].contains { prefix in
                guard leaf.hasPrefix(prefix) else { return false }
                let rest = leaf.dropFirst(prefix.count)
                    .drop { $0 == "." || $0 == " " || $0 == "_" || $0 == "-" }
                return rest.first?.isNumber == true
            }
        }
    }

    private var finishedCount: Int {
        works.filter { w in
            guard let e = progress.entries[w.path], e.total > 0 else { return false }
            return e.page + 1 >= e.total
        }.count
    }

    // MARK: - Primary action

    /// Newest unfinished position anywhere under this series.
    private var inProgress: (path: String, entry: ReadingProgressStore.Entry)? {
        library.leafPaths(under: path)
            .compactMap { leaf in progress.entries[leaf].map { (leaf, $0) } }
            .filter { $0.1.total > 0 && $0.1.page + 1 < $0.1.total }
            .max { $0.1.ts < $1.1.ts }
    }

    private var primaryButton: some View {
        let resume = inProgress
        let label: String
        if let resume {
            let leaf = BrowseModel.splitDisplayName(
                library.node(at: resume.path)?.name
                    ?? WorkTitle.lastComponent(resume.path)).leaf
            label = "続きから読む (\(leaf) p.\(resume.entry.page + 1))"
        } else {
            label = "最初から読む"
        }
        return Button {
            if let resume {
                model.openWork(resume.path, sourceID: "series:\(path)")
            } else if let first = works.first {
                model.openWork(first.path, fromStart: true, sourceID: "series:\(path)")
            }
        } label: {
            Label(label, systemImage: resume == nil ? "book" : "book.fill")
                .font(.headline)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .modifier(PrimaryActionStyle())
        .accessibilityIdentifier("seriesPrimaryBtn")
    }
}

/// The screen's one prominent action: Liquid Glass on iOS 26+, a
/// bordered-prominent capsule before it. Both tinted with the accent.
struct PrimaryActionStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .tint(Theme.accent)
        } else {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(Theme.accent)
        }
    }
}
