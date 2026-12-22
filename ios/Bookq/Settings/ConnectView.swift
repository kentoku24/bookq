import SwiftUI

/// The first screen, once: where the books are.
struct ConnectView: View {
    let onDone: (Credentials) -> Void
    @State private var address = ""
    @State private var problem: String?
    @State private var working = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Spacer()
            Text("蔵書のあるサーバー").font(.title2.weight(.semibold))
            TextField("bookq.example.ts.net", text: $address)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .focused($typing)
                .onSubmit(go)
                .font(.title3)
                .padding(.vertical, 10)
                .overlay(alignment: .bottom) { Rectangle().frame(height: 1).foregroundStyle(Color(.faint)) }
                .accessibilityIdentifier("serverAddress")
            if let problem { Text(problem).font(.callout).foregroundStyle(Color(.quiet)) }
            Button(action: go) {
                Text(working ? "つないでいます…" : "つなぐ")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(Color(.ink))
                    .background(Color(.words), in: .rect(cornerRadius: 10))
            }
            .disabled(working || address.isEmpty)
            .opacity(address.isEmpty ? 0.4 : 1)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: 420)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.ink))
        .foregroundStyle(Color(.words))
        .preferredColorScheme(.dark)
        .onAppear { typing = true }
    }

    private func go() {
        guard let url = Preferences.serverURL(address) else {
            problem = "https:// で始まるアドレスを入れてください。"
            return
        }
        working = true
        problem = nil
        Task {
            defer { working = false }
            let c = Credentials(server: url)
            do {
                // A server that needs no sign-in answers straight away.
                let probe = Client(server: url, bearer: c.bearer) { await c.renew() }
                do {
                    _ = try await probe.data(probe.request("/api/v1/version"))
                } catch Client.Failure.signedOut {
                    try await c.signIn()
                }
                onDone(c)
            } catch let e as Credentials.Failure {
                problem = e.errorDescription
            } catch is Client.Failure {
                problem = "そのアドレスには bookq がありませんでした。"
            } catch {
                problem = "つながりませんでした。アドレスと、Tailscale がオンになっているかを確かめてください。"
            }
        }
    }
}
