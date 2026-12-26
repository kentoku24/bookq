import BookqCore
import SwiftUI

/// ペアリング sheet — pairUI.js equivalent: create (code+QR) / join (6桁) /
/// auto-connect (MATCH) / session info / leave. Auto-approve means the
/// leader never sees an accept button.
struct PairSheet: View {
    @EnvironmentObject private var pair: PairStore
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var joinCode = ""
    @State private var busy = false
    @State private var localError: String?
    @State private var showScanner = false

    var body: some View {
        let items = model.pairSheetItems
        NavigationStack {
            Form {
                statusSection
                if items.contains(.create) { idleSection }
                if items.contains(.connecting) {
                    Section { ProgressView(PairSheetItem.connecting.rawValue) }
                }
                if items.contains(.reconnecting) {
                    Section { ProgressView(PairSheetItem.reconnecting.rawValue) }
                }
                if items.contains(.code) { waitingSection }
                if items.contains(.approval) { pendingSection }
                if items.contains(.session) { sessionSection }
                if items.contains(.leave) { actionsSection(items) }
                if items.contains(.ended) { endedSection }
            }
            .navigationTitle("ペアリング")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .sheet(isPresented: $showScanner) {
            QRScannerSheet { payload in
                showScanner = false
                guard let code = PairJoinCode.extract(payload) else {
                    localError = "ペアリング用QRコードではありません"
                    return
                }
                // The QR's origin must be this server — a code minted by
                // another bookq host cannot JOIN here (web gets this for
                // free by navigating the link's own origin).
                if !PairJoinCode.sameServer(payload: payload,
                                            baseURL: model.config.baseURL) {
                    localError = "別のサーバーのコードです"
                    return
                }
                joinCode = code
                run { try await pair.join(code: code) }
            }
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var statusSection: some View {
        if let err = localError ?? pair.errorText {
            Section {
                Label(err, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
    }

    private var idleSection: some View {
        Group {
            Section("新しいセッション") {
                Button {
                    run { try await pair.create() }
                } label: {
                    Label(PairSheetItem.create.rawValue, systemImage: "qrcode")
                }
                .disabled(busy)
                Button {
                    run { _ = try await pair.match() }
                } label: {
                    Label(PairSheetItem.match.rawValue, systemImage: "bolt.horizontal")
                }
                .disabled(busy)
            }
            Section("コードで参加") {
                TextField("6桁のコード", text: $joinCode)
                    .keyboardType(.numberPad)
                    .onChange(of: joinCode) { _, v in
                        joinCode = String(v.filter(\.isNumber).prefix(6))
                    }
                Button {
                    run { try await pair.join(code: joinCode) }
                } label: {
                    Label(PairSheetItem.join.rawValue, systemImage: "person.2")
                }
                .disabled(joinCode.count != 6 || busy)
                // web pairUI.js スキャン相当 — リーダーの QR をカメラで
                // 読み取って即 JOIN。
                Button {
                    showScanner = true
                } label: {
                    Label(PairSheetItem.scan.rawValue, systemImage: "qrcode.viewfinder")
                }
                .disabled(busy)
            }
        }
    }

    private var waitingSection: some View {
        Section(PairSheetItem.code.rawValue) {
            Text(pair.code ?? "------")
                .font(.system(size: 44, weight: .bold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("pairCode")
            if let code = pair.code,
               let host = model.config.baseURL?.absoluteString,
               let img = QRImage.image(PairInviteLink.payload(
                   origin: host, code: code, guestToken: pair.guestToken)) {
                Image(uiImage: img)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 168, height: 168)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            }
            if let jr = pair.joinRequest {
                Label("\(jr.name) が参加を申請中…", systemImage: "person.crop.circle.badge.clock")
            } else {
                Label("参加者を待っています", systemImage: "hourglass")
                    .foregroundStyle(.secondary)
            }
            Button(role: .destructive) { pair.leave(); dismiss() } label: {
                Label(PairSheetItem.cancel.rawValue, systemImage: "xmark.circle")
            }
        }
    }

    private var pendingSection: some View {
        Section {
            Label(PairSheetItem.approval.rawValue, systemImage: "hourglass")
            Button(role: .destructive) { pair.leave(); dismiss() } label: {
                Label(PairSheetItem.cancel.rawValue, systemImage: "xmark.circle")
            }
        }
    }

    private var sessionSection: some View {
        Section(PairSheetItem.session.rawValue) {
            LabeledContent("あなた", value: pair.role == .leader ? "開始者" : "参加者")
            if let peer = pair.peer {
                LabeledContent("相手", value: "\(peer.name.isEmpty ? peer.role.rawValue : peer.name)")
                if let trust = trustLabel(peer.trust) {
                    LabeledContent("権限", value: trust)
                }
                LabeledContent("状態", value: peerStatusText(peer))
            }
            if let ph = pair.phase {
                LabeledContent("フェーズ", value: phaseText(ph))
            }
        }
    }

    private func actionsSection(_ items: [PairSheetItem]) -> some View {
        Section {
            if items.contains(.kick), let kickTarget = pair.peerId {
                Button(role: .destructive) {
                    Task { try? await pair.kick(memberId: kickTarget) }
                } label: {
                    Label(trustLabel(pair.peer?.trust).map { "\($0)を切断" }
                          ?? PairSheetItem.kick.rawValue,
                          systemImage: "person.crop.circle.badge.xmark")
                }
                .accessibilityIdentifier("pairKick")
            }
            if items.contains(.swapSides) {
                Button { pair.swapSides() } label: {
                    Label(PairSheetItem.swapSides.rawValue,
                          systemImage: "arrow.left.arrow.right")
                }
                .disabled(!pair.canMove)
            }
            Button(role: .destructive) { pair.leave(); dismiss() } label: {
                Label(PairSheetItem.leave.rawValue, systemImage: "link.badge.plus")
            }
        }
    }

    private var endedSection: some View {
        Section {
            Label(PairWords.ended(pair.endReason ?? ""), systemImage: "info.circle")
            Button(PairSheetItem.again.rawValue) {
                localError = nil
                pair.disconnect()
            }
        }
    }

    // MARK: - Labels

    private func trustLabel(_ trust: String?) -> String? {
        switch trust {
        case "member": return "メンバー"
        case "guest": return "ゲスト"
        default: return nil
        }
    }

    private func peerStatusText(_ p: PairPresenceEntry) -> String {
        switch p.status {
        case "active": return p.ready ? "準備完了" : "接続中"
        case "suspended": return "離席中"
        case "offline": return "オフライン"
        default: return p.status
        }
    }

    private func phaseText(_ ph: PairPhase) -> String {
        switch ph {
        case .waiting: return "待機中"
        case .selecting: return "作品選択中"
        case .loading: return "読み込み中"
        case .reading: return "同期読書中"
        case .paused: return "一時停止"
        }
    }

    private func run(_ op: @escaping () async throws -> Void) {
        busy = true; localError = nil
        Task {
            do { try await op() }
            catch PairError.rejected(let reason, _) { localError = reason }
            catch { localError = error.localizedDescription }
            await MainActor.run { busy = false }
        }
    }
}
