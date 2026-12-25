import BookqCore
import SwiftUI

/// Bring two devices together, see how they stand, and part them.
struct PairSheet: View {
    @ObservedObject var pair: PairStore
    let server: URL
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    @State private var problem: String?
    @State private var isScanning = false
    /// The reader came to start something; once both are there, it is done.
    @State private var isStarting = false

    var body: some View {
        NavigationStack {
            List {
                if let problem = problem ?? ended ?? pair.trouble.map(PairWords.reason) {
                    Section { Label(problem, systemImage: "exclamationmark.triangle") }
                }
                switch pair.status {
                case .idle, .ended: start
                case .connecting: connecting
                case .waiting: waiting
                case .pending: pending
                case .paired: paired
                }
            }
            .navigationTitle("ペアリング")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完了") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .tint(Color(.words))
        .onChange(of: pair.status) { before, now in
            if now == .waiting || now == .pending { isStarting = true }
            if now == .paired, isStarting || before == .waiting || before == .pending { dismiss() }
        }
        .sheet(isPresented: $isScanning) {
            QRScannerSheet { text in
                isScanning = false
                scanned(text)
            }
        }
    }

    private var ended: String? {
        if case .ended(let why) = pair.status { PairWords.reason(why) } else { nil }
    }

    // MARK: Before

    @ViewBuilder private var start: some View {
        if !pair.candidates.isEmpty {
            Section("つなぐ相手を選ぶ") {
                ForEach(pair.candidates) { c in
                    Button { run { try await pair.match(c) } } label: {
                        LabeledContent(c.name.isEmpty ? "待機中の端末" : c.name, value: "\(c.age)秒前から")
                    }
                }
            }
        }
        Section {
            Button { run { try await pair.create() } } label: { Label("コードを発行する", systemImage: "qrcode") }
            Button { run { try await pair.match() } } label: { Label("自動で接続", systemImage: "bolt.horizontal") }
        } footer: {
            Text("2台を並べて、1冊を見開きで読みます。自動で接続は、同じアカウントの2台で同時に押すとつながります。")
        }
        Section("コードで参加") {
            TextField("6桁のコード", text: $typed)
                .keyboardType(.numberPad)
                .accessibilityIdentifier("pairCode")
                .onChange(of: typed) { _, new in
                    let digits = String(new.filter { $0.isASCII && $0.isNumber }.prefix(6))
                    if digits != new { typed = digits }
                }
            Button { run { try await pair.join(code: typed) } } label: { Label("参加する", systemImage: "person.2") }
                .disabled(typed.count != 6)
            Button { isScanning = true } label: { Label("QRコードで参加", systemImage: "qrcode.viewfinder") }
        }
    }

    private var connecting: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                Text(pair.member == nil ? "接続中…" : "つなぎ直しています…")
            }
            if pair.member == nil { cancel } else { part }
        }
    }

    private var waiting: some View {
        Section("このコードを相手に入力") {
            if let code = pair.code {
                Text(code)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
                    .accessibilityIdentifier("pairCodeShown")
                if let image = QRImage.make(PairInviteLink.payload(origin: server.absoluteString, code: code, guestToken: pair.guestToken)) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 168, height: 168)
                        .padding(10)
                        .background(.white)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("参加用のQRコード")
                }
            }
            Label("参加者を待っています", systemImage: "hourglass").foregroundStyle(.secondary)
            cancel
        }
    }

    private var pending: some View {
        Section {
            Label("開始者の応答を待っています", systemImage: "hourglass")
            cancel
        }
    }

    // MARK: Together

    @ViewBuilder private var paired: some View {
        Section {
            if let role = pair.role { LabeledContent("あなた", value: PairWords.role(role)) }
            if let peer = pair.peer?.entry {
                LabeledContent("相手", value: peer.name.isEmpty ? PairWords.role(peer.role) : peer.name)
                if let trust = PairWords.trust(peer.trust) { LabeledContent("権限", value: trust) }
                LabeledContent("状態", value: PairWords.status(peer))
            }
            if let phase = pair.phase { LabeledContent("いま", value: PairWords.phase(phase)) }
        }
        Section {
            Button { pair.swapSides() } label: { Label("左右を入れ替える", systemImage: "arrow.left.arrow.right") }
                .disabled(!pair.isReading)
            if pair.role == .leader, let peer = pair.peer?.entry {
                Button(role: .destructive) { run { try await pair.removePeer() } } label: {
                    Label("\(PairWords.trust(peer.trust) ?? "相手")を切断", systemImage: "person.crop.circle.badge.xmark")
                }
                .accessibilityIdentifier("pairKick")
            }
            part
        }
    }

    private var cancel: some View { leave("キャンセル") {} }
    private var part: some View { leave("ペアを解除") { dismiss() } }

    private func leave(_ title: String, _ done: @escaping () -> Void) -> some View {
        Button(role: .destructive) {
            isStarting = false
            pair.leave()
            done()
        } label: { Label(title, systemImage: "xmark.circle") }
    }

    // MARK: Doing

    private func scanned(_ text: String) {
        guard let code = PairJoinCode.extract(text) else { problem = "ペアリング用のQRコードではありません"; return }
        guard PairJoinCode.sameServer(payload: text, baseURL: server) else { problem = "別のサーバーのコードです"; return }
        typed = code
        run { try await pair.join(code: code) }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        problem = nil
        isStarting = pair.member == nil
        Task {
            do { try await action() }
            catch PairError.refused(let why) { problem = PairWords.reason(why) }
            catch PairError.disconnected { problem = PairWords.reason("offline") }
            catch {}
        }
    }
}
