import BookqCore
import SwiftUI

/// What is set once. Anything that matters while reading is in the reader.
struct SettingsView: View {
    let account: Account
    let onSignOut: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var room = Preferences.shared.roomGB
    @State private var used = 0
    @State private var kept: [(path: LibraryPath, title: String)] = []
    @State private var hidden: [Work]?
    @State private var asking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("自動で置いておく量", selection: $room) {
                        ForEach([1, 2, 4, 8, 16, 32], id: \.self) { Text("\($0) GB まで").tag($0) }
                    }
                    LabeledContent("いま使っている量", value: Int64(used).formatted(.byteCount(style: .file)))
                    ForEach(kept, id: \.path) { k in
                        Text(k.title).swipeActions {
                            Button("外す") {
                                account.store.setKept(k.path, false)
                                Task { await account.originals.remove(k.path); await load() }
                            }
                        }
                    }
                } header: {
                    Text("端末にある本")
                } footer: {
                    Text("読みかけの巻と次の巻は、Wi-Fi につながっているあいだに自動で端末に入ります。古いものから消えます。")
                }
                Section("隠している作品") {
                    if let hidden {
                        if hidden.isEmpty { Text("ありません").foregroundStyle(.secondary) }
                        ForEach(hidden) { w in
                            HStack {
                                Text(w.title)
                                Spacer()
                                Button("棚に戻す") { unhide(w) }.buttonStyle(.borderless)
                            }
                        }
                    } else {
                        Text("サーバーにつながると表示します").foregroundStyle(.secondary)
                    }
                }
                Section {
                    LabeledContent("サーバー", value: account.server.host() ?? "")
                    if let e = account.credentials.email { LabeledContent("アカウント", value: e) }
                    Button("サインアウト", role: .destructive) { asking = true }
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完了") { dismiss() } } }
            .confirmationDialog("サインアウトしますか？", isPresented: $asking, titleVisibility: .visible) {
                Button("サインアウト", role: .destructive, action: onSignOut)
            } message: {
                Text("端末にある本と読んだ場所は残り、同じアカウントで入り直すと元に戻ります。")
            }
        }
        .preferredColorScheme(.dark)
        .tint(Color(.words))
        .onChange(of: room) { _, new in Preferences.shared.roomGB = new }
        .task { await load() }
        .task { hidden = try? await account.client.hiddenWorks() }
    }

    private func load() async {
        let store = account.store
        let (usage, books) = await Task.detached { (store.usage(), store.keptBooks()) }.value
        used = usage.values.reduce(0) { $0 + $1.bytes }
        kept = books.map { path in
            let w = account.library.work(with: path)
            let label = w?.books.first { $0.path == path }?.label ?? ""
            return (path, [w?.title ?? path.raw, label].joined(separator: " "))
        }
    }

    private func unhide(_ w: Work) {
        Task {
            try? await account.client.setHidden(w.roots, false)
            hidden = try? await account.client.hiddenWorks()
            await account.library.refresh()
        }
    }
}
