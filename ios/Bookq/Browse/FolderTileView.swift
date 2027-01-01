import BookqCore
import SwiftUI

/// The visual of one browse tile/row/card for a folder. Cover = `/thumb/`
/// single image, or `/api/v1/thumb-sprite` composite when `thumbs` has 2+
/// entries. The cover is the hero: 2:3, rounded, hairline-bordered, with
/// reading progress along its bottom edge; the title sits below in two
/// lines so long manga titles stay readable.
struct FolderTileView: View {
    let path: String
    let node: TreeNode
    var layout: AppConfig.LayoutMode = .tile
    var progress: Double = 0
    /// Search-result metadata — badge row under the title (artist≤2,tag≤4).
    var meta: ComicMetadata? = nil
    /// Visibility presentation (showAll only): badge text + whether
    /// the caller renders the eye toggle.
    var vis: VisibilityStore.Presentation? = nil
    /// spec §6 `.off-unavail` — offline/connecting + no download record:
    /// greyscale + dimmed + "オフライン" badge (tap rejected upstream).
    var unavailable: Bool = false
    /// The file is damaged: says so under the name.
    var isBroken = false
    /// `/thumb` width bucket (ThumbWidth) for the cover's pixel size.
    var thumbWidth: Int = 400
    /// Cover box (points) from `BrowseCover.coverSize` — decoded at this
    /// size so the grid's cover prefetch hits the same request.
    var coverSize: CGSize? = nil

    @EnvironmentObject private var model: AppModel

    /// Row thumbnail heights (points) — list is a dense index, card a
    /// browsable row with a readable cover.
    static func rowThumbHeight(_ layout: AppConfig.LayoutMode) -> CGFloat {
        layout == .card ? 84 : 52
    }

    var body: some View {
        Group {
            switch layout {
            case .tile: tileBody
            case .list, .card: rowBody(thumbHeight: Self.rowThumbHeight(layout))
            }
        }
        .saturation(unavailable ? 0 : 1)
        .opacity(unavailable ? 0.55 : 1)
    }

    // MARK: - Tile

    private var tileBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Fixed-ratio cover box — a resizable image reports its
            // intrinsic size as the ideal width and would overflow the
            // grid column; the clear box proposes a bounded frame and the
            // image fills+clips inside it.
            Color.clear
                .aspectRatio(Theme.coverAspect, contentMode: .fit)
                .overlay { cover }
                .overlay(alignment: .bottom) { CoverProgressBar(fraction: progress) }
                .clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.coverCorner)
                        .strokeBorder(Theme.hairline, lineWidth: 1)
                }
                .overlay(alignment: .top) { unavailableBadge }
                // Web parity: hidden tiles are NOT dimmed — `is-hidden`
                // has no visual rule; the badge alone marks them.
                .overlay(alignment: .topLeading) { visBadge }
                .readerZoomSource("tile:\(path)")
            titleStack
        }
    }

    // MARK: - Rows (list / card)

    private func rowBody(thumbHeight: CGFloat) -> some View {
        HStack(spacing: 12) {
            Color.clear
                .frame(width: thumbHeight * Theme.coverAspect, height: thumbHeight)
                .overlay { cover }
                .overlay(alignment: .bottom) { CoverProgressBar(fraction: progress, height: 2) }
                .clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner * 0.6))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.coverCorner * 0.6)
                        .strokeBorder(Theme.hairline, lineWidth: 1)
                }
                .overlay(alignment: .topLeading) { visBadge }
                .readerZoomSource("tile:\(path)")
            titleStack
            Spacer(minLength: 0)
            if unavailable { unavailableBadge }
        }
        .padding(.vertical, 6)
        // The download button sits over the trailing edge (caller).
        .padding(.trailing, 48)
        .contentShape(Rectangle())
    }

    // MARK: - Parts

    private var cover: some View {
        RemoteImageView(url: BrowseCover.folderURL(path: path, node: node, api: model.api,
                                                   thumbWidth: thumbWidth),
                        contentMode: .fill, decodeSize: coverSize)
    }

    private var displayName: (leaf: String, parent: String?) {
        BrowseModel.splitDisplayName(node.name)
    }

    private var titleStack: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(displayName.leaf)
                .font(layout == .list ? .body.weight(.semibold)
                                      : .subheadline.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let parent = displayName.parent {
                Text(parent)
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            if isBroken {
                // The name's colour: the disabled tile dims it once already.
                Text(BrokenVolumes.notice)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let meta, meta.has_metadata {
                metadataBadges(meta)
            }
        }
    }

    /// `.off-unavail-badge` equivalent.
    @ViewBuilder
    private var unavailableBadge: some View {
        if unavailable {
            Text("オフライン")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.black.opacity(0.7), in: Capsule())
                .foregroundStyle(.white)
                .padding(5)
        }
    }

    @ViewBuilder
    private var visBadge: some View {
        if let badge = vis?.badge {
            Text(badge)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.black.opacity(0.7), in: Capsule())
                .foregroundStyle(.white)
                .padding(5)
                .accessibilityIdentifier("visBadge:\(path)")
        }
    }

    /// `tile-metadata` equivalent — artist ≤2 (🎨), tags ≤4 (🏷). Badges
    /// WRAP like the web's flex row (a rigid HStack would demand a minimum
    /// width larger than the tile column and overflow the grid cell).
    @ViewBuilder
    private func metadataBadges(_ meta: ComicMetadata) -> some View {
        let badges = meta.artist.prefix(2).map { ("🎨", $0) }
            + meta.tags.prefix(4).map { ("🏷", $0) }
        if !badges.isEmpty {
            FlowLayout(spacing: 3) {
                ForEach(Array(badges.enumerated()), id: \.offset) { _, b in
                    Text(b.0 + " " + b.1)
                        .font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.surfaceRaised, in: Capsule())
                        .lineLimit(1)
                }
            }
            .padding(.top, 2)
        }
    }
}
