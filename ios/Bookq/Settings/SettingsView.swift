import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var offline: OfflineStore
    @Environment(\.dismiss) private var dismiss
    @State private var version: String = ""
    @State private var urlDraft: String = ""
    @State private var imageCacheBytes: Int64 = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("サーバー") {
                    TextField("https://…", text: $urlDraft)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if urlDraft != model.config.serverURLString {
                        Button("接続先を変更") {
                            model.config.serverURLString = urlDraft
                            model.serverURLChanged()
                            dismiss()
                        }
                    }
                    Toggle("原本を取得（/image）", isOn: Binding(
                        get: { model.config.originalImages },
                        set: { model.config.originalImages = $0 }))
                }
                Section("アカウント") {
                    if let user = model.auth.user {
                        LabeledContent("ユーザー", value: user.name)
                        LabeledContent("メール", value: user.email)
                    }
                    if model.auth.token != nil {
                        Button("ログアウト", role: .destructive) {
                            model.logout()
                            dismiss()
                        }
                    }
                }
                Section("情報") {
                    LabeledContent("サーバーバージョン", value: version)
                    LabeledContent("画像キャッシュ（合計）", value: cacheText)
                    LabeledContent("オフライン保存", value: offlineText)
                    Button("画像キャッシュをクリア") {
                        Task {
                            await RemoteImageLoader.shared.clearAllCaches()
                            URLCache.shared.removeAllCachedResponses()
                            imageCacheBytes = await RemoteImageDiskCache.shared.totalBytes()
                        }
                    }
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { dismiss() }
                }
            }
        }
        .onAppear {
            urlDraft = model.config.serverURLString
            Task {
                version = (try? await model.api?.version().version) ?? "不明"
            }
        }
        .task {
            imageCacheBytes = await RemoteImageDiskCache.shared.totalBytes()
        }
    }

    private var cacheText: String {
        let mb = Double(imageCacheBytes) / 1_000_000
        return mb >= 1000 ? String(format: "%.1f GB", mb / 1000)
                          : String(format: "%.0f MB", mb)
    }

    private var offlineText: String {
        let mb = Double(offline.totalBytes) / 1_000_000
        let size = mb >= 1000
            ? String(format: "%.1f GB", mb / 1000)
            : String(format: "%.0f MB", mb)
        return "\(offline.workCount) 作品・\(size)"
    }
}
