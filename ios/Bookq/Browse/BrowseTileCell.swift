import BookqCore
import SwiftUI

/// One interactive browse cell — the folder tile plus its sibling
/// controls (download button, showAll eye) and the long-press menu.
/// Shared by browse levels and search results so both behave alike.
/// Controls are siblings in a ZStack, never inside the tile Button: a
/// Button inside a Button label never receives taps.
struct BrowseTileCell: View {
    let path: String
    let node: TreeNode
    var meta: ComicMetadata? = nil
    /// The file is damaged: the tile stays, says so, and does nothing.
    var isBroken = false
    /// Explicit cell width from the row-chunked grid (points).
    let width: CGFloat
    @ObservedObject var library: LibraryStore
    let onTap: () -> Void
    var onSaveError: (String) -> Void = { _ in }

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @Environment(OfflineStore.self) private var offline
    @EnvironmentObject private var visibility: VisibilityStore
    /// Observed here, not through `library`: the grid reconfigures a cell
    /// only when its item changes, and nothing else publishes when only
    /// connectivity flips (BrowseGrid).
    @EnvironmentObject private var online: OnlineStatusStore
    @Environment(\.displayScale) private var displayScale
    /// Set inside the browse grid: the level view confirms a delete.
    @Environment(\.offlineDeletePrompt) private var deletePrompt
    /// The confirmation this cell shows itself when nothing hosts it.
    @State private var pendingDelete: OfflineDeleteRequest?

    var body: some View {
        let layout = model.config.layoutMode
        let rowMode = layout != .tile
        let leaves = library.leafPaths(under: path)
        let pres = visibility.presentation(path, editable: visibility.isTopLevel(path))
        let fraction = progress.progress(for: path, leaves: leaves)
        let name = BrowseModel.splitDisplayName(node.name).leaf
        // spec §6 greying — leaf tiles without a download record render
        // dimmed + badged (the tap is rejected in `openWork`).
        let unavailable = library.tileUnavailable(
            path: path, episodeLike: BrowseModel.hasOnlyImages(node),
            isOnline: online.isOnline)
        ZStack(alignment: rowMode ? .trailing : .topTrailing) {
            Button(action: onTap) {
                FolderTileView(
                    path: path, node: node, layout: layout,
                    progress: fraction, meta: meta, vis: pres,
                    unavailable: unavailable, isBroken: isBroken,
                    thumbWidth: BrowseCover.thumbWidth(layout: layout, cellWidth: width,
                                                       scale: displayScale),
                    coverSize: BrowseCover.coverSize(layout: layout, cellWidth: width))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBroken)
            .accessibilityLabel(name)
            .accessibilityValue(isBroken ? BrokenVolumes.notice
                : fraction > 0 ? "\(Int((min(fraction, 1) * 100).rounded()))% 読了" : "")
            // The dimming alone says nothing to VoiceOver (the web marks
            // it aria-disabled); the tile stays tappable for the notice.
            .accessibilityHint(unavailable ? "ダウンロードしていないため、オフラインでは読めません" : "")
            .accessibilityIdentifier("tile:\(path)")
            .accessibilityAddTraits(.isButton)
            // An empty menu does not open.
            .contextMenu { if !isBroken { menu(leaves: leaves, pres: pres) } }

            if pres?.toggle == true {
                // Tile: bottom-trailing corner of the cover; rows: left of
                // the download button.
                VisibilityEyeButton(path: path, hidden: pres?.hidden == true,
                                    onError: onSaveError)
                    .padding(rowMode
                             ? EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 44)
                             : EdgeInsets(top: max(0, width / Theme.coverAspect - 44),
                                          leading: 0, bottom: 0, trailing: 0))
            }
            if !leaves.isEmpty {
                OfflineButton(path: path, leaves: leaves, store: offline)
            }
        }
        .offlineDeleteConfirmation($pendingDelete) { request in
            offline.delete(path: request.path, leaves: request.leaves)
        }
    }

    /// 削除 from the menu is confirmed first, like the Downloads tab — it
    /// removed a whole series at once.
    private func requestDelete(leaves: [String]) {
        let request = OfflineDeleteRequest.make(path: path, leaves: leaves,
                                                offline: offline, library: library)
        if let deletePrompt {
            deletePrompt.perform(request)
        } else {
            pendingDelete = request
        }
    }

    // MARK: - Long-press menu (spec 7.2)

    @ViewBuilder
    private func menu(leaves: [String], pres: VisibilityStore.Presentation?) -> some View {
        let isWork = !BrowseModel.drillsDown(node)
        Button {
            if isWork {
                model.openWork(path, sourceID: "tile:\(path)")
            } else if let target = SeriesHeader.opening(works: library.volumes(of: path),
                                                        leaves: leaves,
                                                        entry: { progress.entries[$0] }) {
                model.openWork(target.path, fromStart: target.fromStart)
            }
        } label: {
            Label("読む", systemImage: "book")
        }
        Button {
            if isWork {
                model.openWork(path, fromStart: true, sourceID: "tile:\(path)")
            } else if let first = leaves.first {
                model.openWork(first, fromStart: true)
            }
        } label: {
            Label("最初から読む", systemImage: "arrow.counterclockwise")
        }
        if !leaves.isEmpty {
            downloadItems(leaves: leaves)
        }
        if let pres, pres.toggle {
            Button {
                Task {
                    do {
                        try await VisibilityEyeButton.toggle(
                            path, hidden: pres.hidden, in: visibility)
                    } catch {
                        onSaveError("保存失敗")
                    }
                }
            } label: {
                pres.hidden
                    ? Label("表示", systemImage: "eye")
                    : Label("非表示", systemImage: "eye.slash")
            }
        }
    }

    @ViewBuilder
    private func downloadItems(leaves: [String]) -> some View {
        switch offline.buttonState(path, leaves: leaves) {
        case .idle:
            Button { offline.download(path: path, leaves: leaves) } label: {
                Label("ダウンロード", systemImage: "arrow.down.circle")
            }
        case .partial:
            Button { offline.download(path: path, leaves: leaves) } label: {
                Label("ダウンロード", systemImage: "arrow.down.circle")
            }
            Button(role: .destructive) { requestDelete(leaves: leaves) } label: {
                Label("削除", systemImage: "trash")
            }
        case .complete, .confirmDelete:
            Button(role: .destructive) { requestDelete(leaves: leaves) } label: {
                Label("削除", systemImage: "trash")
            }
        case .downloading, .listing:
            Button { offline.stop(path: path) } label: {
                Label("ダウンロードを停止", systemImage: "stop.circle")
            }
        case .stopping, .deleting:
            EmptyView()
        }
    }
}

/// "このフォルダを読む" cell for mixed folders / root loose images. Self
/// tiles always open the reader at their own path (web `data-read-self`
/// → loadImages) — never drillsDown, or a mixed folder would drill
/// instead of reading its own images.
struct SelfTileCell: View {
    let path: String
    let node: TreeNode
    let width: CGFloat
    @ObservedObject var library: LibraryStore

    @EnvironmentObject private var model: AppModel
    @Environment(OfflineStore.self) private var offline
    /// Observed for the greying — see `BrowseTileCell.online`.
    @EnvironmentObject private var online: OnlineStatusStore
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let layout = model.config.layoutMode
        let rowMode = layout != .tile
        // spec §6: a self tile is always episode-like — grey unless its
        // own record is downloaded.
        let unavailable = library.tileUnavailable(path: path, episodeLike: true,
                                                  isOnline: online.isOnline)
        ZStack(alignment: rowMode ? .trailing : .topTrailing) {
            Button {
                model.openWork(path, sourceID: "self:\(path)")
            } label: {
                SelfTileView(node: node, path: path, layout: layout,
                             unavailable: unavailable,
                             thumbWidth: BrowseCover.thumbWidth(layout: layout, cellWidth: width,
                                                                scale: displayScale),
                             coverSize: BrowseCover.coverSize(layout: layout, cellWidth: width))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("このフォルダを読む")
            .accessibilityHint(unavailable ? "ダウンロードしていないため、オフラインでは読めません" : "")
            .accessibilityIdentifier("selfTile:\(path)")
            .accessibilityAddTraits(.isButton)
            .contextMenu {
                Button { model.openWork(path, sourceID: "self:\(path)") } label: {
                    Label("読む", systemImage: "book")
                }
                Button { model.openWork(path, fromStart: true, sourceID: "self:\(path)") } label: {
                    Label("最初から読む", systemImage: "arrow.counterclockwise")
                }
            }
            // the self-tile is itself the download target
            OfflineButton(path: path, leaves: [path], store: offline)
        }
    }
}

/// Visual of the self tile.
struct SelfTileView: View {
    let node: TreeNode
    let path: String
    var layout: AppConfig.LayoutMode = .tile
    /// spec §6 `.off-unavail` — same offline badge treatment as
    /// FolderTileView.
    var unavailable: Bool = false
    var thumbWidth: Int = 400
    /// Cover box (points) — see `FolderTileView.coverSize`.
    var coverSize: CGSize? = nil
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if layout == .tile {
                VStack(alignment: .leading, spacing: 6) {
                    Color.clear
                        .aspectRatio(Theme.coverAspect, contentMode: .fit)
                        .overlay { cover }
                        .clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner))
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.coverCorner)
                                .strokeBorder(Theme.hairline, lineWidth: 1)
                        }
                        .overlay(alignment: .bottomLeading) { glyph }
                        .readerZoomSource("self:\(path)")
                    Text("このフォルダを読む")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                }
            } else {
                let h = FolderTileView.rowThumbHeight(layout)
                HStack(spacing: 12) {
                    Color.clear
                        .frame(width: h * Theme.coverAspect, height: h)
                        .overlay { cover }
                        .clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner * 0.6))
                        .readerZoomSource("self:\(path)")
                    Text("このフォルダを読む").font(.body.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .padding(.trailing, 48)
                .contentShape(Rectangle())
            }
        }
        .saturation(unavailable ? 0 : 1)
        .opacity(unavailable ? 0.55 : 1)
        .overlay(alignment: .top) {
            if unavailable {
                Text("オフライン")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.black.opacity(0.7), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(5)
            }
        }
    }

    private var glyph: some View {
        Image(systemName: "book.fill")
            .font(.caption)
            .foregroundStyle(.white)
            .padding(6)
            .background(.black.opacity(0.55), in: Circle())
            .padding(6)
            .accessibilityHidden(true)
    }

    /// The root loose-image tile has no folder thumb — its first image
    /// child stands in (`BrowseCover.selfURL`), so the cover is never blank.
    private var cover: some View {
        RemoteImageView(url: BrowseCover.selfURL(path: path, node: node, api: model.api,
                                                 thumbWidth: thumbWidth),
                        contentMode: .fill, decodeSize: coverSize)
    }
}

/// Shared eye toggle (browse + search results) — visibility.js
/// `.visibility-toggle`: self match unhides by the stored key. The glyph
/// stays small; the hit area is a full 44 pt.
struct VisibilityEyeButton: View {
    let path: String
    let hidden: Bool
    var onError: (String) -> Void = { _ in }
    @EnvironmentObject private var visibility: VisibilityStore

    var body: some View {
        Button {
            Task {
                do {
                    try await Self.toggle(path, hidden: hidden, in: visibility)
                } catch {
                    onError("保存失敗")
                }
            }
        } label: {
            Image(systemName: hidden ? "eye.slash.fill" : "eye.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.55), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hidden ? "再表示する" : "非表示にする")
        .accessibilityIdentifier("visToggle:\(path)")
    }

    /// A self match unhides by the stored key (it may differ in case or
    /// normalization from the tapped path); anything else hides the path.
    static func toggle(_ path: String, hidden: Bool,
                       in visibility: VisibilityStore) async throws {
        let m = visibility.hiddenMatch(path)
        let target = (m?.kind == .self_) ? (m?.key ?? path) : path
        try await visibility.setHidden(target, hidden: !hidden)
    }
}
