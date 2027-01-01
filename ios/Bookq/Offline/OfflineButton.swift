import BookqCore
import SwiftUI

/// `offlineControlsHtml` equivalent — circular button with the
/// idle/downloading/partial/complete/confirm-delete state machine.
/// Tap: idle→download, downloading→abort, partial→popover, complete→confirm.
/// The disc is drawn at 32 pt so it does not cover the art, but the
/// button claims a full 44 pt square (HIG minimum) around it.
struct OfflineButton: View {
    let path: String
    let leaves: [String]
    /// Observed per property (`@Observable`): a button re-renders for its
    /// own state, and follows `progressPct` only while it shows the ring.
    let store: OfflineStore

    @State private var showPartialSheet = false
    /// Set inside the browse grid: its cells are UIKit-hosted
    /// (`UIHostingConfiguration`, no presenting view controller of their
    /// own), so the partial choice is handed to the level view that hosts
    /// the grid and presented from there.
    @Environment(\.offlinePartialPrompt) private var partialPrompt

    private var pct: Double {
        if let p = store.progressPct[path] { return p }
        return store.partialProgress(leaves: leaves).pct
    }

    var body: some View {
        // Once per render: the state walks the work's leaves and their
        // records (`partialProgress`), and the ring, glyph, colour and
        // label all read it — as a computed property it was walked five
        // times, and the dialog's title twice more on every render.
        let state = store.buttonState(path, leaves: leaves)
        // Only while the dialog is up; its title and delete label share it.
        let partial = showPartialSheet ? store.partialProgress(leaves: leaves) : nil
        Button(action: tapped) {
            ZStack {
                Circle()
                    .fill(.black.opacity(0.55))
                    .overlay(Circle().strokeBorder(Theme.hairline))
                    .frame(width: 32, height: 32)
                if state == .downloading || state == .listing {
                    Circle()
                        .stroke(Theme.track, lineWidth: 2.5)
                        .frame(width: 21, height: 21)
                    Circle()
                        .trim(from: 0, to: state == .listing ? 0.25 : max(pct, 0.02))
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .frame(width: 21, height: 21)
                        .rotationEffect(.degrees(-90))
                    if state == .downloading {
                        // abort affordance — web ■
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(.white)
                            .frame(width: 7, height: 7)
                    }
                } else {
                    Image(systemName: Self.icon(state))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Self.iconColor(state))
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .confirmationDialog(
            "一部ダウンロード済み (\(partial?.cached ?? 0)/\(partial?.total ?? 0) ページ)",
            isPresented: $showPartialSheet, titleVisibility: .visible
        ) {
            Button("続きをダウンロード") { store.download(path: path, leaves: leaves) }
            Button("削除 (\(partial?.cached ?? 0) ページ)",
                   role: .destructive) {
                store.delete(path: path, leaves: leaves, onlyDownloads: true)
            }
            Button("キャンセル", role: .cancel) {}
        }
        .takenBackWhenHidden(showPartialSheet ? path : nil) { showPartialSheet = false }
        .accessibilityLabel(Self.accessibility(state))
        .accessibilityIdentifier("offlineBtn:\(path)")
    }

    static func icon(_ state: OfflineStore.BtnState) -> String {
        switch state {
        case .idle: return "arrow.down"
        case .partial: return "arrow.down.circle"
        case .complete: return "checkmark"
        case .confirmDelete: return "trash.fill"
        case .stopping, .deleting, .listing: return "ellipsis"
        case .downloading: return "stop.fill"
        }
    }

    static func iconColor(_ state: OfflineStore.BtnState) -> Color {
        switch state {
        case .complete: return .green
        case .confirmDelete: return .red
        case .partial: return Theme.accent
        default: return .white
        }
    }

    static func accessibility(_ state: OfflineStore.BtnState) -> String {
        switch state {
        case .idle: return "ダウンロード"
        case .downloading: return "ダウンロード中（タップで停止）"
        case .partial: return "一部ダウンロード済み"
        case .complete: return "完了（タップで削除確認）"
        case .confirmDelete: return "確認: もう一度タップで削除"
        case .deleting: return "削除中"
        case .stopping: return "停止中"
        case .listing: return "一覧取得中"
        }
    }

    /// Read afresh at the tap, not from the last render.
    private func tapped() {
        switch store.buttonState(path, leaves: leaves) {
        case .idle:
            store.download(path: path, leaves: leaves)
        case .downloading, .listing:
            store.stop(path: path)
        case .partial:
            if let partialPrompt {
                partialPrompt.perform(OfflinePartialPrompt(path: path, leaves: leaves))
            } else {
                showPartialSheet = true
            }
        case .complete, .confirmDelete:
            // armConfirm: first tap arms (3s), second tap consumes → delete
            store.armConfirm(path) {
                store.delete(path: path, leaves: leaves, onlyDownloads: true)
            }
        case .stopping, .deleting:
            break
        }
    }
}

/// A partial download's "continue or delete" choice, raised by an
/// `OfflineButton` whose host does not present it itself (see `partialPrompt`).
struct OfflinePartialPrompt: Identifiable, Equatable {
    let path: String
    let leaves: [String]
    /// By bytes: NFC and NFD spellings are two works.
    var id: String { ServerPath.key(path) }
}

/// Receiver for `OfflinePartialPrompt`. Equal by `token` (the hosting
/// level), not by closure — closures are not comparable, and an
/// environment value that never compares equal invalidates every
/// dependent on every update.
struct OfflinePartialPromptAction: Equatable {
    let token: String
    let perform: (OfflinePartialPrompt) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.token == rhs.token }
}

extension EnvironmentValues {
    /// nil = the button presents its own dialog.
    @Entry var offlinePartialPrompt: OfflinePartialPromptAction? = nil
}

extension View {
    /// The partial-download dialog for prompts raised from grid cells —
    /// same title and choices as `OfflineButton`'s own.
    func offlinePartialDialog(_ prompt: Binding<OfflinePartialPrompt?>,
                              store: OfflineStore) -> some View {
        modifier(OfflinePartialDialog(prompt: prompt, store: store))
    }
}

private struct OfflinePartialDialog: ViewModifier {
    @Binding var prompt: OfflinePartialPrompt?
    let store: OfflineStore

    func body(content: Content) -> some View {
        let p = prompt.map { store.partialProgress(leaves: $0.leaves) }
        content.confirmationDialog(
            "一部ダウンロード済み (\(p?.cached ?? 0)/\(p?.total ?? 0) ページ)",
            isPresented: Binding(get: { prompt != nil },
                                 set: { if !$0 { prompt = nil } }),
            titleVisibility: .visible,
            presenting: prompt
        ) { item in
            Button("続きをダウンロード") { store.download(path: item.path, leaves: item.leaves) }
            Button("削除 (\(store.partialProgress(leaves: item.leaves).cached) ページ)",
                   role: .destructive) {
                store.delete(path: item.path, leaves: item.leaves, onlyDownloads: true)
            }
            Button("キャンセル", role: .cancel) {}
        }
        .takenBackWhenHidden(prompt?.path) { prompt = nil }
    }
}
