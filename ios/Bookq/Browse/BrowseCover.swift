import BookqCore
import SwiftUI

/// Cover of one browse cell: its size, `/thumb` URL and decode request.
///
/// This is the ONE place a browse cover request is assembled. The cells
/// (`FolderTileView` / `SelfTileView`, through `RemoteImageView` with
/// `decodeSize`) and the grid's cover prefetch both call it with the
/// same inputs, so a prefetched decode is stored under exactly the
/// `ImageRequest` the cell later asks for — a hit, not a second decode
/// (the c91d5d76 entry's `BrowseCellMetrics.coverPixelSize` idea).
@MainActor
enum BrowseCover {
    /// Cover box in points: the tile's 2:3 cover is the cell's full width;
    /// list and card rows use a fixed-height 2:3 thumbnail.
    static func coverSize(layout: AppConfig.LayoutMode, cellWidth: CGFloat) -> CGSize {
        switch layout {
        case .tile:
            return CGSize(width: cellWidth, height: cellWidth / Theme.coverAspect)
        case .list, .card:
            let h = FolderTileView.rowThumbHeight(layout)
            return CGSize(width: h * Theme.coverAspect, height: h)
        }
    }

    /// `/thumb` width bucket for the cover's pixel width.
    static func thumbWidth(layout: AppConfig.LayoutMode, cellWidth: CGFloat,
                           scale: CGFloat) -> Int {
        ThumbWidth.bucket(points: coverSize(layout: layout, cellWidth: cellWidth).width,
                          scale: scale)
    }

    /// A folder tile's cover: the multi-thumb sprite when the folder has
    /// 2+ sub-covers, else its single `/thumb`.
    static func folderURL(path: String, node: TreeNode, api: BookqAPI?,
                          thumbWidth: Int) -> URL? {
        guard let api else { return nil }
        if let thumbs = node.thumbs, thumbs.count >= 2,
           let spec = BrowseModel.multiThumbSpec(thumbs.count) {
            return api.thumbSpriteURL(folder: path, names: Array(thumbs.prefix(9)),
                                      rows: spec.rows, w: thumbWidth)
        }
        guard let thumb = node.thumb, !thumb.isEmpty else { return nil }
        // Root-level loose images have no parent folder; thumb is root-relative.
        return api.thumbURL(folder: path, name: thumb, w: thumbWidth)
    }

    /// A "read self" tile's cover: the folder's own thumb, else its first
    /// image child (the root loose-image tile has no folder thumb).
    static func selfURL(path: String, node: TreeNode, api: BookqAPI?,
                        thumbWidth: Int) -> URL? {
        guard let api else { return nil }
        let thumb = node.thumb.flatMap { $0.isEmpty ? nil : $0 }
            ?? node.children?.first(where: \.isImage)?.name
        guard let thumb else { return nil }
        return api.thumbURL(folder: path, name: thumb, w: thumbWidth)
    }

    /// The decode request for a cover of `coverSize` points — the same
    /// static `RemoteImageView` uses for its own request (aspect-fill,
    /// 1× resolution, the page's recorded aspect ratio).
    static func request(url: URL, coverSize: CGSize, scale: CGFloat) -> ImageRequest? {
        RemoteImageView.imageRequest(
            for: url, layoutSize: coverSize, displayScale: scale,
            contentMode: .fill, resolutionScale: 1,
            aspectRatio: ImagePipeline.shared.aspectRatio(for: url))
    }
}
