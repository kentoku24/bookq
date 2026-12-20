import BookqCore
import SwiftUI

/// ダウンロード tab (spec 7.5): every downloaded work in one list — the
/// place to see what is readable offline, how much space it takes, and
/// to free it. Rows group the per-leaf offline records by work.
struct DownloadsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                if let library = model.library {
                    DownloadsList(library: library)
                } else {
                    DownloadsEmptyState()
                }
            }
            .background(Theme.canvas)
            .navigationTitle("ダウンロード")
            .navigationBarTitleDisplayMode(.large)
        }
        .shellToast()
    }
}

private struct DownloadsEmptyState: View {
    var body: some View {
        ContentUnavailableView {
            Label("ダウンロード済みの作品はありません", systemImage: "arrow.down.circle")
        } description: {
            Text("作品のダウンロードボタンで保存すると、オフラインでも読めます。")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("downloadsEmpty")
    }
}

private struct DownloadsList: View {
    @ObservedObject var library: LibraryStore

    @EnvironmentObject private var model: AppModel
    @Environment(OfflineStore.self) private var offline
    @EnvironmentObject private var progress: ReadingProgressStore
    /// Observed so a hide/unhide, or entering showAll, re-lists the rows
    /// (`downloadGroups` filters hidden works with it).
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore
    @Environment(\.displayScale) private var displayScale
    @State private var pendingDelete: DownloadGroup?

    private static let thumbHeight: CGFloat = 84

    var body: some View {
        // Until the hidden roots are known nothing is visible (fail-closed
        // `isVisible`): wait for them like a browse level does, instead of
        // saying nothing is downloaded.
        switch online.isOnline && !visibility.showAll ? visibility.blockedState : .none {
        case .loading:
            ProgressView("読込中…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .error:
            VStack(spacing: 10) {
                Text("取得失敗").foregroundStyle(.red).font(.callout)
                Button("再試行") { visibility.retry() }
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .none:
            list
        }
    }

    @ViewBuilder
    private var list: some View {
        // Read the store once per render: records + in-flight downloads.
        let groups = library.downloadGroups()
        if groups.isEmpty {
            DownloadsEmptyState()
        } else {
            List {
                Section {
                    ForEach(groups) { row($0) }
                } header: {
                    summary(groups)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .confirmationDialog(
                deleteTitle,
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible,
                presenting: pendingDelete
            ) { group in
                Button("削除", role: .destructive) {
                    // A download may have started between the swipe and
                    // this answer; deleting under it would let it write
                    // the records back with pages missing.
                    if activeDownloads(group).isEmpty {
                        offline.delete(path: group.key, leaves: group.leaves)
                    }
                    pendingDelete = nil
                }
                Button("キャンセル", role: .cancel) { pendingDelete = nil }
            } message: { group in
                Text("\(ByteCountFormatter.string(fromByteCount: group.bytes, countStyle: .file)) が端末から削除されます。")
            }
        }
    }

    private var deleteTitle: String {
        guard let pendingDelete else { return "" }
        return "「\(WorkTitle.of(pendingDelete.key, in: library).title)」を削除しますか？"
    }

    /// Same count as the ⋯ menu and Settings (`DownloadGroup.summary`).
    private func summary(_ groups: [DownloadGroup]) -> some View {
        let summary = DownloadGroup.summary(groups)
        return HStack {
            Text("合計 \(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))")
                .font(.headline)
                .foregroundStyle(.primary)
            Spacer()
            Text("\(summary.works) 作品")
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryText)
        }
        .textCase(nil)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("downloadsTotal")
    }

    // MARK: - Row

    private func row(_ group: DownloadGroup) -> some View {
        let sourceID = "download:\(group.key)"
        return Button {
            open(group, sourceID: sourceID)
        } label: {
            HStack(spacing: 14) {
                Color.clear
                    .frame(width: Self.thumbHeight * Theme.coverAspect, height: Self.thumbHeight)
                    .overlay { RemoteImageView(url: coverURL(group), contentMode: .fill) }
                    .clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner * 0.6))
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.coverCorner * 0.6)
                            .strokeBorder(Theme.hairline, lineWidth: 1)
                    }
                    .readerZoomSource(sourceID)
                VStack(alignment: .leading, spacing: 4) {
                    let names = WorkTitle.of(group.key, in: library)
                    Text(names.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(2)
                    if let chapter = names.chapter {
                        Text(chapter)
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                            .lineLimit(1)
                    }
                    Text(detailLine(group))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.secondaryText)
                    stateView(group)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Theme.surface)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            rowAction(group, tinted: true)
        }
        .contextMenu {
            rowAction(group, tinted: false)
        }
        .accessibilityIdentifier("downloadRow:\(group.key)")
    }

    /// 削除 for a settled work; 停止 while one of its downloads runs —
    /// deleting under a running download only lets it write the records
    /// back (the tile's button offers stop-only in that state, too).
    @ViewBuilder
    private func rowAction(_ group: DownloadGroup, tinted: Bool) -> some View {
        let active = activeDownloads(group)
        if active.isEmpty {
            // Not role .destructive in the swipe: that animates the row
            // away before the confirmation is answered.
            Button(role: tinted ? nil : .destructive) {
                pendingDelete = group
            } label: {
                Label("削除", systemImage: "trash")
            }
            .tint(.red)
        } else {
            Button {
                active.forEach { offline.stop(path: $0) }
            } label: {
                Label("停止", systemImage: "stop.circle")
            }
            .tint(.orange)
        }
    }

    private func detailLine(_ group: DownloadGroup) -> String {
        var parts: [String] = []
        if group.pageCount > 0 { parts.append("\(group.pageCount) ページ") }
        if group.leaves.count > 1 { parts.append("\(group.leaves.count) 冊") }
        if group.bytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: group.bytes, countStyle: .file))
        }
        return parts.joined(separator: "・")
    }

    @ViewBuilder
    private func stateView(_ group: DownloadGroup) -> some View {
        let active = activeDownloads(group)
        if !active.isEmpty {
            DownloadRowProgress(paths: active)
        } else if group.isComplete {
            Label("完了", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
        } else {
            Label("一部 \(Int((group.fraction * 100).rounded()))%",
                  systemImage: "circle.lefthalf.filled")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
        }
    }

    /// Downloads feeding this group: the tapped path (often the group key
    /// itself), any of its leaves, or an ancestor folder whose download
    /// spans several works.
    private func activeDownloads(_ group: DownloadGroup) -> [String] {
        offline.downloading.filter { path in
            ServerPath.same(path, group.key)
                || ServerPath.same(library.inFlightWorkKey(for: path), group.key)
                || ServerPath.isDescendant(group.key, of: path)
        }.sorted()
    }

    private func coverURL(_ group: DownloadGroup) -> URL? {
        guard let api = model.api, let leaf = group.coverLeaf,
              let name = group.coverName else { return nil }
        return api.thumbURL(folder: leaf, name: name,
                            w: ThumbWidth.bucket(points: Self.thumbHeight * Theme.coverAspect,
                                                 scale: displayScale))
    }

    /// Opens the newest unfinished leaf of the work, else its first leaf —
    /// a series folder has no pages of its own to open.
    private func open(_ group: DownloadGroup, sourceID: String) {
        let target = group.leaves
            .compactMap { leaf in progress.entries[leaf].map { (leaf, $0) } }
            .filter { $0.1.total > 0 && !$0.1.isFinished }
            .max { $0.1.ts < $1.1.ts }?.0
            ?? group.leaves.first
        guard let target else { return }
        model.openWork(target, sourceID: sourceID)
    }
}

/// A downloads row's bar while its work downloads. Its own view so that
/// only it follows `progressPct`, which a download writes for every page:
/// the list — which regroups every record (`downloadGroups()`) — renders
/// again when a download starts, stops or records a chapter, not per page.
private struct DownloadRowProgress: View {
    /// The downloads feeding the row (`DownloadsList.activeDownloads`).
    let paths: [String]
    @Environment(OfflineStore.self) private var offline

    var body: some View {
        let values = paths.compactMap { offline.progressPct[$0] }
        let pct = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        VStack(alignment: .leading, spacing: 3) {
            ProgressView(value: pct)
                .tint(Theme.accent)
            Text("ダウンロード中 \(Int((pct * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.accent)
        }
    }
}
