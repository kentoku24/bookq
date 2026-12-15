import BookqCore
import Foundation

/// Small value-typed model consumed by the UIKit browse cells. It contains
/// only the state needed for one rendered cell — no TreeNode subtree — so
/// diffing can update exactly the cells whose display state changed.
struct BrowseCellModel: Hashable {
    enum Kind: String, Hashable {
        case folder
        case selfTile
        case searchResult
    }

    var id: String
    var path: String
    var kind: Kind
    var title: String
    var subtitle: String?
    var coverURL: URL?
    var layoutRaw: String
    var progress: Double
    var metadataText: String?
    var visibilityBadge: String?
    var visibilityHidden: Bool
    var showsVisibilityToggle: Bool
    var unavailable: Bool
    var showsOfflineButton: Bool
    var offlineStateRaw: String
    var offlineProgress: Double
    var offlineCached: Int
    var offlineTotal: Int
    var accessibilityLabel: String

    var layoutMode: AppConfig.LayoutMode {
        AppConfig.LayoutMode(rawValue: layoutRaw) ?? .tile
    }

    var mainAccessibilityIdentifier: String {
        kind == .selfTile ? "selfTile:\(path)" : "tile:\(path)"
    }

    static func id(for kind: Kind, path: String) -> String {
        // Diffable identity must be byte-exact. Swift String equality is
        // Unicode-canonical, while Linux library filenames can carry both
        // sides of a canonically equivalent pair as distinct server paths.
        let encoded = Data(path.utf8).base64EncodedString()
        return "\(kind.rawValue)|\(encoded)"
    }

    /// Build one cell from browse/search state without retaining the source
    /// node. `visibility` and offline values are already-flattened snapshots;
    /// the parent keeps ownership of the action state machines.
    static func make(
        path: String,
        node: TreeNode,
        kind: Kind,
        layout: AppConfig.LayoutMode,
        api: BookqAPI?,
        progress: Double,
        metadata: ComicMetadata?,
        visibility: VisibilityStore.Presentation?,
        unavailable: Bool,
        showsOfflineButton: Bool,
        offlineState: OfflineStore.BtnState,
        offlineProgress: Double,
        offlineCached: Int,
        offlineTotal: Int
    ) -> BrowseCellModel {
        let display = BrowseModel.splitDisplayName(node.name)
        let title = kind == .selfTile ? "このフォルダを読む" : display.leaf
        return BrowseCellModel(
            id: id(for: kind, path: path),
            path: path,
            kind: kind,
            title: title,
            subtitle: kind == .selfTile ? nil : display.parent,
            coverURL: coverURL(api: api, path: path, node: node),
            layoutRaw: layout.rawValue,
            progress: progress,
            metadataText: metadataText(for: metadata ?? node.metadata),
            visibilityBadge: visibility?.badge,
            visibilityHidden: visibility?.hidden == true,
            showsVisibilityToggle: visibility?.toggle == true,
            unavailable: unavailable,
            showsOfflineButton: showsOfflineButton,
            offlineStateRaw: offlineState.rawValue,
            offlineProgress: offlineProgress,
            offlineCached: offlineCached,
            offlineTotal: offlineTotal,
            accessibilityLabel: title)
    }

    /// Cover resolution for one tree node. Multi-thumb folders retain the
    /// server's composite sprite because a single UIImageView cell cannot
    /// render `coverUrls` as a grid. Otherwise the server-resolved `/thumb/…`
    /// URL wins over the legacy folder-relative thumb reconstruction.
    static func coverURL(api: BookqAPI?, path: String, node: TreeNode,
                         width: Int = 400) -> URL? {
        guard let api else { return nil }
        if let thumbs = node.thumbs, thumbs.count >= 2,
           let spec = BrowseModel.multiThumbSpec(thumbs.count) {
            return api.thumbSpriteURL(
                folder: path,
                names: Array(thumbs.prefix(9)),
                rows: spec.rows,
                w: width)
        }
        if let cover = node.coverUrl, !cover.isEmpty,
           let resolved = serverResolvedCoverURL(cover, baseURL: api.baseURL, width: width) {
            return resolved
        }
        guard let thumb = node.thumb, !thumb.isEmpty else { return nil }
        return api.thumbURL(folder: path, name: thumb, w: width)
    }

    /// Server-resolved cover URLs are already endpoint paths. Only merge the
    /// width variant into their query; every other query parameter survives.
    /// Replacing an existing `w` keeps width variants distinct rather than
    /// producing ambiguous duplicate parameters.
    static func serverResolvedCoverURL(_ coverUrl: String, baseURL: URL,
                                       width: Int) -> URL? {
        let url: URL?
        if coverUrl.hasPrefix("/") {
            url = URL(string: coverUrl, relativeTo: baseURL)
        } else {
            url = URL(string: coverUrl)
        }
        guard let url,
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: true)
        else { return nil }
        var items = comps.queryItems ?? []
        let widthItem = URLQueryItem(name: "w", value: String(width))
        if let index = items.firstIndex(where: { $0.name == "w" }) {
            items[index] = widthItem
        } else {
            items.append(widthItem)
        }
        comps.queryItems = items
        return comps.url
    }

    /// Search metadata badges in one compact text row for the UIKit cell:
    /// same caps as the web/SwiftUI implementation (artist ≤2, tags ≤4).
    static func metadataText(for metadata: ComicMetadata?) -> String? {
        guard let metadata, metadata.has_metadata else { return nil }
        let badges = metadata.artist.prefix(2).map { "🎨 \($0)" }
            + metadata.tags.prefix(4).map { "🏷 \($0)" }
        return badges.isEmpty ? nil : badges.joined(separator: "  ")
    }
}
