import BookqCore
import SwiftUI

/// A request to delete a work's downloads. Every place that deletes one —
/// the Downloads tab and a tile's long-press menu — confirms it the same
/// way first (`offlineDeleteConfirmation`): the tile menu deleted at once,
/// a whole series of possibly gigabytes, with no way back while offline.
struct OfflineDeleteRequest: Identifiable, Equatable {
    let path: String
    let leaves: [String]
    let title: String
    let bytes: Int64
    /// By bytes: NFC and NFD spellings are two works.
    var id: String { ServerPath.key(path) }

    /// The request for `path` and its leaves: the work's title with the
    /// volume (the series name alone read like the whole series would go)
    /// and the bytes its records hold.
    @MainActor
    static func make(path: String, leaves: [String], offline: OfflineStore,
                     library: LibraryStore?) -> OfflineDeleteRequest {
        let targets = ServerPathSet(leaves + [path])
        let bytes = targets.reduce(Int64(0)) { $0 + (offline.records[$1]?.bytes ?? 0) }
        return OfflineDeleteRequest(path: path, leaves: leaves,
                                    title: WorkTitle.full(path, in: library), bytes: bytes)
    }
}

/// Receiver for a delete request raised by a grid cell, which is UIKit-
/// hosted and has no presenter of its own (see `OfflinePartialPromptAction`).
/// Equal by `token`, not by closure.
struct OfflineDeletePromptAction: Equatable {
    let token: String
    let perform: (OfflineDeleteRequest) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.token == rhs.token }
}

extension EnvironmentValues {
    /// nil = the cell presents the confirmation itself.
    @Entry var offlineDeletePrompt: OfflineDeletePromptAction? = nil
}

extension View {
    /// The one delete confirmation: 「題名」を削除しますか？, how much leaves
    /// the device, 削除 / キャンセル. `onConfirm` deletes.
    func offlineDeleteConfirmation(_ request: Binding<OfflineDeleteRequest?>,
                                   onConfirm: @escaping (OfflineDeleteRequest) -> Void) -> some View {
        confirmationDialog(
            request.wrappedValue.map { "「\($0.title)」を削除しますか？" } ?? "",
            isPresented: Binding(get: { request.wrappedValue != nil },
                                 set: { if !$0 { request.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: request.wrappedValue
        ) { item in
            Button("削除", role: .destructive) {
                onConfirm(item)
                request.wrappedValue = nil
            }
            Button("キャンセル", role: .cancel) { request.wrappedValue = nil }
        } message: { item in
            Text("\(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)) が端末から削除されます。")
        }
        .takenBackWhenHidden(request.wrappedValue?.path) { request.wrappedValue = nil }
    }
}
