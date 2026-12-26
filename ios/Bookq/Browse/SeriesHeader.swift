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
            return e.isFinished
        }.count
    }

    // MARK: - Primary action

    /// What the one button does, by how far the series is read.
    enum Primary: Equatable {
        /// A volume in progress (the newest): resume it where it was left.
        case resume(path: String, page: Int)
        /// Nothing read yet: start the first volume.
        case start(path: String)
        /// Some volumes finished, none in progress: the unread one that
        /// follows the volume finished last — not the first volume again.
        case next(path: String)
        /// Every volume finished: read again from the first.
        case reread(path: String)

        var path: String {
            switch self {
            case .resume(let p, _), .start(let p), .next(let p), .reread(let p): return p
            }
        }
    }

    /// `works` in display order; `leaves` every leaf under the series (a
    /// volume in progress may be a chapter inside one).
    static func primary(works: [String], leaves: [String],
                        entry: (String) -> ReadingProgressStore.Entry?) -> Primary? {
        if let resume = leaves
            .compactMap({ leaf in entry(leaf).map { (leaf, $0) } })
            .filter({ $0.1.total > 0 && !$0.1.isFinished })
            .max(by: { $0.1.ts < $1.1.ts }) {
            return .resume(path: resume.0, page: resume.1.page)
        }
        guard let first = works.first else { return nil }
        // When each volume was finished; nil for an unread one. "Unread"
        // is only what this device knows — an earlier volume may have been
        // read elsewhere, or have dropped out of the positions it keeps —
        // so the next one is looked for after the volume finished last, and
        // among all of them only when nothing follows it.
        let finishedAt = works.map { w in
            entry(w).flatMap { $0.total > 0 && $0.isFinished ? $0.ts : nil }
        }
        guard let last = finishedAt.indices.filter({ finishedAt[$0] != nil })
            .max(by: { finishedAt[$0]! < finishedAt[$1]! }) else { return .start(path: first) }
        let unread = finishedAt.indices.filter { finishedAt[$0] == nil }
        if let i = unread.first(where: { $0 > last }) ?? unread.first {
            return .next(path: works[i])
        }
        return .reread(path: first)
    }

    /// What opening a whole shelf or download group reads (the tile menu's
    /// 読む, a Downloads row): the leaf the header's button would open, and
    /// whether from its first page. `works` are the volumes the header
    /// lists; a shelf without any goes by its leaves. A single book opens
    /// as its tile does, at its saved page.
    static func opening(works: [String] = [], leaves: [String],
                        entry: (String) -> ReadingProgressStore.Entry?)
        -> (path: String, fromStart: Bool)? {
        if leaves.count == 1 { return (leaves[0], false) }
        guard let action = primary(works: works.isEmpty ? leaves : works, leaves: leaves,
                                   entry: entry) else { return nil }
        if case .resume = action { return (action.path, false) }
        return (action.path, true)
    }

    private var primary: Primary? {
        Self.primary(works: works.map(\.path), leaves: library.leafPaths(under: path),
                     entry: { progress.entries[$0] })
    }

    private func leafName(_ p: String) -> String {
        BrowseModel.splitDisplayName(library.node(at: p)?.name ?? WorkTitle.lastComponent(p)).leaf
    }

    private var primaryButton: some View {
        let action = primary
        let label: String
        switch action {
        case .resume(let p, let page)?: label = "続きから読む (\(leafName(p)) p.\(page + 1))"
        case .start(let p)?: label = "読み始める (\(leafName(p)))"
        case .next(let p)?: label = "次を読む (\(leafName(p)))"
        case .reread?, nil: label = "最初から読む"
        }
        return Button {
            switch action {
            case .resume(let p, _)?:
                model.openWork(p, sourceID: "series:\(path)")
            case .start(let p)?, .next(let p)?, .reread(let p)?:
                model.openWork(p, fromStart: true, sourceID: "series:\(path)")
            case nil:
                break
            }
        } label: {
            Label(label, systemImage: { if case .resume? = action { return "book.fill" }; return "book" }())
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
