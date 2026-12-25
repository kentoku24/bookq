import BookqCore
import SwiftUI
import UIKit

/// One entry of a browse item's long-press menu.
struct BrowseMenuItem: Identifiable {
    let title: String
    let systemImage: String
    var isDestructive = false
    let perform: @MainActor () -> Void

    var id: String { title }

    @MainActor var action: UIAction {
        UIAction(title: title, image: UIImage(systemName: systemImage),
                 attributes: isDestructive ? .destructive : []) { _ in perform() }
    }
}

/// The long-press menu (spec 7.2), shared by the grid's cells and the
/// walkable shelf so that both offer the same actions.
@MainActor
enum BrowseMenu {
    /// A folder or work. `open` gets the path to read and whether from
    /// the first page.
    static func items(path: String, node: TreeNode, leaves: [String],
                      progress: ReadingProgressStore, offline: OfflineStore,
                      visibility: VisibilityStore,
                      open: @escaping @MainActor (_ path: String, _ fromStart: Bool) -> Void,
                      requestDelete: @escaping @MainActor () -> Void,
                      onSaveError: @escaping @MainActor (String) -> Void) -> [BrowseMenuItem] {
        let isWork = !BrowseModel.drillsDown(node)
        var out = [
            BrowseMenuItem(title: "読む", systemImage: "book") {
                if isWork {
                    open(path, false)
                } else if let target = resumeTarget(leaves: leaves, entry: { progress.entries[$0] }) {
                    open(target, false)
                }
            },
            BrowseMenuItem(title: "最初から読む", systemImage: "arrow.counterclockwise") {
                if isWork {
                    open(path, true)
                } else if let first = leaves.first {
                    open(first, true)
                }
            },
        ]
        if !leaves.isEmpty {
            out += downloadItems(path: path, leaves: leaves, offline: offline,
                                 requestDelete: requestDelete)
        }
        if let pres = visibility.presentation(path, editable: visibility.isTopLevel(path)),
           pres.toggle {
            out.append(BrowseMenuItem(title: pres.hidden ? "表示" : "非表示",
                                      systemImage: pres.hidden ? "eye" : "eye.slash") {
                Task {
                    do {
                        try await VisibilityEyeButton.toggle(path, hidden: pres.hidden, in: visibility)
                    } catch {
                        onSaveError("保存失敗")
                    }
                }
            })
        }
        return out
    }

    /// A "read this folder itself" item. `offline`: where there is no
    /// button of its own for it (the shelf), the download of just these
    /// pages is in the menu too.
    static func selfItems(path: String, offline: OfflineStore? = nil,
                          requestDelete: @escaping @MainActor () -> Void = {},
                          open: @escaping @MainActor (_ path: String, _ fromStart: Bool) -> Void)
        -> [BrowseMenuItem] {
        [BrowseMenuItem(title: "読む", systemImage: "book") { open(path, false) },
         BrowseMenuItem(title: "最初から読む", systemImage: "arrow.counterclockwise") {
             open(path, true)
         }] + (offline.map {
             downloadItems(path: path, leaves: [path], offline: $0, requestDelete: requestDelete)
         } ?? [])
    }

    private static func downloadItems(path: String, leaves: [String], offline: OfflineStore,
                                      requestDelete: @escaping @MainActor () -> Void)
        -> [BrowseMenuItem] {
        let download = BrowseMenuItem(title: "ダウンロード", systemImage: "arrow.down.circle") {
            offline.download(path: path, leaves: leaves)
        }
        let delete = BrowseMenuItem(title: "削除", systemImage: "trash", isDestructive: true,
                                    perform: requestDelete)
        switch offline.buttonState(path, leaves: leaves) {
        case .idle: return [download]
        case .partial: return [download, delete]
        case .complete, .confirmDelete: return [delete]
        case .downloading, .listing:
            return [BrowseMenuItem(title: "ダウンロードを停止", systemImage: "stop.circle") {
                offline.stop(path: path)
            }]
        case .stopping, .deleting: return []
        }
    }

    /// A shelf has no pages of its own — "読む" continues the newest
    /// unfinished leaf under it, else starts at its first leaf.
    static func resumeTarget(leaves: [String],
                             entry: (String) -> ReadingProgressStore.Entry?) -> String? {
        let inProgress = leaves.compactMap { leaf in entry(leaf).map { (leaf, $0) } }
            .filter { $0.1.total > 0 && !$0.1.isFinished }
            .max { $0.1.ts < $1.1.ts }
        return inProgress?.0 ?? leaves.first
    }
}

/// The menu as SwiftUI buttons (`.contextMenu`).
struct BrowseMenuButtons: View {
    let items: [BrowseMenuItem]

    var body: some View {
        ForEach(items) { item in
            Button(role: item.isDestructive ? .destructive : nil, action: item.perform) {
                Label(item.title, systemImage: item.systemImage)
            }
        }
    }
}
