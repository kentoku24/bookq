import BookqCore
import SwiftUI

/// `/thumb` width buckets the server is asked for. The smallest bucket
/// that covers the cell's pixel width wins: a 110 pt tile on a 3× phone
/// fetches 400, a large shelf cover 800, a 44 pt list thumb 200 — every
/// cover stays sharp without decoding pixels nobody sees.
enum ThumbWidth {
    static let buckets = [200, 400, 800]

    static func bucket(points: CGFloat, scale: CGFloat) -> Int {
        let px = points * max(scale, 1)
        return buckets.first { CGFloat($0) >= px } ?? buckets[buckets.count - 1]
    }
}

/// Display strings for a leaf (continue shelf, downloads): the work it
/// belongs to as the title, the leaf itself as the chapter line.
enum WorkTitle {
    @MainActor
    static func of(_ path: String, in library: LibraryStore?) -> (title: String, chapter: String?) {
        let leafName = library?.node(at: path)?.name ?? lastComponent(path)
        let leaf = BrowseModel.splitDisplayName(leafName)
        let parentPath = library?.parentPath(of: path) ?? ""
        if !parentPath.isEmpty {
            let parentName = library?.node(at: parentPath)?.name ?? lastComponent(parentPath)
            return (BrowseModel.splitDisplayName(parentName).leaf, leaf.leaf)
        }
        // A root-level node: a flattened chain ("Series/vol1" as one
        // name) still reads as series + volume.
        if let parent = leaf.parent { return (parent, leaf.leaf) }
        return (leaf.leaf, nil)
    }

    static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

extension View {
    /// Registers this view as the reader zoom transition's source. A
    /// no-op without a namespace (Reduce Motion, previews) and before
    /// iOS 18, where the zoom transition does not exist.
    func readerZoomSource(_ id: String) -> some View {
        modifier(ReaderZoomSource(id: id))
    }

    /// Bottom toast shared by both tabs: download results from the
    /// offline store, and the shell's own notices.
    func shellToast() -> some View {
        modifier(ShellToast())
    }
}

private struct ReaderZoomSource: ViewModifier {
    let id: String
    @Environment(\.readerZoomNamespace) private var namespace

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), let namespace {
            content.matchedTransitionSource(id: id, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner))
            }
        } else {
            content
        }
    }
}

private struct ShellToast: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var offline: OfflineStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let text = offline.toast ?? model.notice
        content
            .overlay(alignment: .bottom) {
                if let text {
                    Text(text)
                        .font(.subheadline)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.hairline))
                        .padding(.bottom, 24)
                        .transition(reduceMotion
                                    ? .opacity
                                    : .move(edge: .bottom).combined(with: .opacity))
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: text)
    }
}

/// Reading progress along a cover's bottom edge: a faint full-width track
/// with the accent fill on top, so 0 % and "no data" never look alike
/// (nothing is drawn without progress at all).
struct CoverProgressBar: View {
    let fraction: Double
    var height: CGFloat = 3

    var body: some View {
        if fraction > 0 {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.track)
                    Rectangle()
                        .fill(Theme.accent)
                        .frame(width: geo.size.width * min(fraction, 1))
                }
            }
            .frame(height: height)
            .accessibilityHidden(true)
        }
    }
}

/// Row-chunked grid with explicit cell widths. LazyVGrid children under
/// `.searchable` receive shifting proposals and keep stale/unequal
/// frames, so taps landed on neighboring cells; explicit widths keep
/// every frame — and so every hit region — deterministic.
struct TileGrid<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    let columns: Int
    let cellWidth: CGFloat
    var spacing: CGFloat = 12
    @ViewBuilder let cell: (Item) -> Cell

    var body: some View {
        LazyVStack(alignment: .leading, spacing: spacing * 1.5) {
            ForEach(Array(stride(from: 0, to: items.count, by: max(columns, 1))),
                    id: \.self) { start in
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(items[start..<min(start + columns, items.count)]) { item in
                        cell(item).frame(width: cellWidth, alignment: .top)
                    }
                    ForEach(0..<max(0, start + columns - items.count), id: \.self) { _ in
                        Color.clear.frame(width: cellWidth, height: 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Column count + cell width for a content width. Tile layout fits as
/// many `minimum`-wide columns as possible; row layouts use one.
struct GridMetrics {
    let columns: Int
    let cellWidth: CGFloat

    init(width: CGFloat, tile: Bool, minimum: CGFloat, spacing: CGFloat = 12) {
        let cols = BrowseModel.gridColumns(isTileLayout: tile, minimum: minimum,
                                           availableWidth: width, spacing: spacing)
        columns = max(cols, 1)
        cellWidth = max((width - spacing * CGFloat(columns - 1)) / CGFloat(columns), 1)
    }
}

/// Section title row: a heading with an optional trailing count.
struct SectionHeading: View {
    let title: String
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
    }
}
