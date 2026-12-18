import BookqCore
import Foundation

/// Value snapshot of one browse tile. Built once per level/state change so
/// scrolling never walks the tree, formats metadata, or resolves cover URLs
/// on the main thread per cell.
struct BrowseItem: Hashable {
    enum Kind: Hashable {
        case folder
        case selfTile
    }

    var id: String
    var kind: Kind
    var path: String
    var title: String
    var parentTitle: String?
    var coverURL: URL?
    var progress: Double
    var metadataText: String?
    var unavailable: Bool
    var visBadge: String?
    var visToggle: Bool
    var visHidden: Bool
    var leaves: [String]
    var showOffline: Bool

    var accessibilityIdentifier: String {
        switch kind {
        case .folder: return "tile:\(path)"
        case .selfTile: return "selfTile:\(path)"
        }
    }

    static func coverURL(path: String, node: TreeNode, api: BookqAPI?,
                         allowSprite: Bool = true) -> URL? {
        guard let api else { return nil }
        if allowSprite, let thumbs = node.thumbs, thumbs.count >= 2,
           let spec = BrowseModel.multiThumbSpec(thumbs.count) {
            return api.thumbSpriteURL(folder: path,
                                      names: Array(thumbs.prefix(9)),
                                      rows: spec.rows, w: 400)
        }
        guard let thumb = node.thumb, !thumb.isEmpty else { return nil }
        return api.thumbURL(folder: path.isEmpty ? "" : path,
                            name: thumb, w: 400)
    }

    static func metadataText(_ meta: ComicMetadata?) -> String? {
        guard let meta, meta.has_metadata else { return nil }
        let badges = meta.artist.prefix(2).map { "🎨 \($0)" }
            + meta.tags.prefix(4).map { "🏷 \($0)" }
        return badges.isEmpty ? nil : badges.joined(separator: "  ")
    }
}

/// Builds browse items from the current store state. All derived queries
/// (`leafPaths`, visibility, progress, offline) happen once per level
/// update instead of once per cell body evaluation.
@MainActor
enum BrowseItemBuilder {
    static func folderItem(
        path: String,
        node: TreeNode,
        library: LibraryStore,
        progress: ReadingProgressStore,
        visibility: VisibilityStore,
        online: OnlineStatusStore,
        api: BookqAPI?,
        metadataOverride: ComicMetadata? = nil
    ) -> BrowseItem {
        let leaves = library.leafPaths(under: path)
        let pres = visibility.presentation(
            path, editable: visibility.isTopLevel(path))
        let name = BrowseModel.splitDisplayName(node.name)
        let meta = metadataOverride ?? node.metadata
        return BrowseItem(
            id: BrowsePathKey.stableID(prefix: "folder", path: path),
            kind: .folder,
            path: path,
            title: name.leaf,
            parentTitle: name.parent,
            coverURL: BrowseItem.coverURL(path: path, node: node, api: api),
            progress: progress.progress(for: path, leaves: leaves),
            metadataText: BrowseItem.metadataText(meta),
            unavailable: online.isOnline
                ? false
                : library.tileUnavailable(
                    path: path, episodeLike: BrowseModel.hasOnlyImages(node)),
            visBadge: pres?.badge,
            visToggle: pres?.toggle == true,
            visHidden: pres?.hidden == true,
            leaves: leaves,
            showOffline: !leaves.isEmpty)
    }

    static func selfTileItem(
        path: String,
        node: TreeNode,
        library: LibraryStore,
        progress: ReadingProgressStore,
        visibility: VisibilityStore,
        online: OnlineStatusStore,
        api: BookqAPI?
    ) -> BrowseItem {
        let pres = visibility.presentation(
            path, editable: visibility.isTopLevel(path))
        return BrowseItem(
            id: BrowsePathKey.stableID(prefix: "self", path: path),
            kind: .selfTile,
            path: path,
            title: "このフォルダを読む",
            parentTitle: nil,
            // A self-tile reads one folder; keep its single cover rather
            // than turning it into a sibling-folder multi-thumb sprite.
            coverURL: BrowseItem.coverURL(path: path, node: node, api: api,
                                          allowSprite: false),
            progress: 0,
            metadataText: nil,
            unavailable: online.isOnline
                ? false
                : library.tileUnavailable(path: path, episodeLike: true),
            visBadge: pres?.badge,
            visToggle: pres?.toggle == true,
            visHidden: pres?.hidden == true,
            leaves: [path],
            showOffline: true)
    }
}
