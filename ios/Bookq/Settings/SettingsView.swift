import SwiftUI

/// Settings sheet (spec 7.6), opened from `settingsBtn` on every browse
/// level: server, account, image quality, reading preferences (the same
/// sections the in-reader sheet shows), image cache, offline storage and
/// version. The old URLCache row is gone — images never pass through it.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                ServerSection(config: model.config, onDone: { dismiss() })
                AccountSection(auth: model.auth, onLogout: {
                    model.logout()
                    dismiss()
                })
                ImageQualitySection(config: model.config)
                ReaderPreferencesSections()
                StorageSections()
                VersionSection()
            }
            .scrollContentBackground(.hidden)
            .background(Theme.canvas)
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { dismiss() }
                        .accessibilityIdentifier("settingsDone")
                }
            }
        }
    }
}

// MARK: - サーバー

/// Changing the server logs out (a Bearer token must never travel to a
/// different host), so the change asks once before it happens.
private struct ServerSection: View {
    @ObservedObject var config: AppConfig
    let onDone: () -> Void
    @EnvironmentObject private var model: AppModel
    @State private var urlDraft = ""
    @State private var confirming = false

    var body: some View {
        Section {
            TextField("https://…", text: $urlDraft)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { if changed { confirming = true } }
            if changed {
                Button("接続先を変更") { confirming = true }
                    .confirmationDialog("接続先を変更するとログアウトします",
                                        isPresented: $confirming,
                                        titleVisibility: .visible) {
                        Button("変更してログアウト", role: .destructive) {
                            config.serverURLString = urlDraft
                            model.serverURLChanged()
                            onDone()
                        }
                        Button("キャンセル", role: .cancel) {}
                    }
            }
        } header: {
            Text("サーバー")
        }
        .onAppear { urlDraft = config.serverURLString }
    }

    private var changed: Bool {
        let draft = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !draft.isEmpty && draft != config.serverURLString
    }
}

// MARK: - アカウント

private struct AccountSection: View {
    /// Observed directly: the account changes on login/refresh, and
    /// AppModel does not republish AuthManager's changes.
    @ObservedObject var auth: AuthManager
    let onLogout: () -> Void

    var body: some View {
        Section("アカウント") {
            if let user = auth.user {
                LabeledContent("ユーザー", value: user.name)
                LabeledContent("メール", value: user.email)
            } else {
                Text("ログインしていません")
                    .foregroundStyle(Theme.secondaryText)
            }
            if auth.token != nil {
                Button("ログアウト", role: .destructive, action: onLogout)
            }
        }
    }
}

// MARK: - 原本画像

private struct ImageQualitySection: View {
    @ObservedObject var config: AppConfig

    var body: some View {
        Section {
            Toggle("原本画像を取得", isOn: $config.originalImages)
        } header: {
            Text("画像")
        } footer: {
            Text("オンにすると、サーバーで変換していない元の画像（/image）を読み込みます。通信量が増えます。")
        }
    }
}

// MARK: - 画像キャッシュ / オフライン保存

private struct StorageSections: View {
    @EnvironmentObject private var model: AppModel
    @Environment(OfflineStore.self) private var offline
    /// `ImagePipeline` byte-cache size; nil while it is being measured
    /// (a directory walk, done off-main by the pipeline).
    @State private var imageCacheBytes: Int64?
    @State private var clearing = false

    var body: some View {
        Section {
            LabeledContent("使用量", value: imageCacheText)
            Button("画像キャッシュを消去", role: .destructive) {
                clearing = true
                imageCacheBytes = nil
                Task {
                    await ImagePipeline.shared.clearDiskCache()
                    ImagePipeline.shared.clearMemory()
                    imageCacheBytes = await ImagePipeline.shared.diskUsageBytes()
                    clearing = false
                }
            }
            .disabled(clearing)
        } header: {
            Text("画像キャッシュ")
        } footer: {
            Text("一度表示したページと表紙を端末に保存し、次回からは通信せずに表示します。消去しても、ダウンロード済みの作品は残ります。")
        }
        .task { imageCacheBytes = await ImagePipeline.shared.diskUsageBytes() }

        Section("オフライン保存") {
            if let library = model.library {
                OfflineStorageTotal(library: library)
            } else {
                LabeledContent("合計", value: offlineText)
            }
            KeptRoomPicker(config: model.config)
        }
    }

    private var imageCacheText: String {
        guard let imageCacheBytes else { return "計算中…" }
        return ByteCountFormatter.string(fromByteCount: imageCacheBytes, countStyle: .file)
    }

    /// Before a library exists: the records themselves (with one,
    /// `OfflineStorageTotal` counts).
    private var offlineText: String {
        let size = ByteCountFormatter.string(fromByteCount: offline.totalBytes, countStyle: .file)
        return "\(offline.workCount) 作品・\(size)"
    }
}

// MARK: - バージョン

private struct VersionSection: View {
    @EnvironmentObject private var model: AppModel
    @State private var serverVersion: String?

    var body: some View {
        Section("バージョン") {
            LabeledContent("アプリ", value: appVersion)
            LabeledContent("サーバー", value: serverVersion ?? "確認中…")
        }
        .task {
            serverVersion = (try? await model.api?.version().version) ?? "不明"
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// 「オフライン保存 合計」 — the count the ⋯ menu and the Downloads tab show
/// (`LibraryStore.downloadSummary`). Its own view so it observes the
/// library: works are grouped by the tree, which a refresh can change
/// while Settings is open.
private struct OfflineStorageTotal: View {
    @ObservedObject var library: LibraryStore
    /// Observed here, the only place that counts: a hide/unhide or a
    /// change of connectivity recounts (they decide which works count).
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore

    var body: some View {
        let summary = library.downloadSummary()
        let size = Self.size(summary.bytes)
        LabeledContent("ダウンロードした分", value: Self.size(summary.downloadedBytes))
        LabeledContent("自動で保存した分", value: Self.size(summary.automaticBytes))
        LabeledContent("合計", value: "\(summary.works) 作品・\(size)")
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct KeptRoomPicker: View {
    @ObservedObject var config: AppConfig
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Picker("自動で置いておく量", selection: Binding(
            get: { config.keptGigabytes },
            set: { model.chooseKeptGigabytes($0) }
        )) {
            ForEach(AppConfig.keptGigabytesChoices, id: \.self) { Text("\($0) GB まで").tag($0) }
        }
        .accessibilityIdentifier("keptRoom")
    }
}
