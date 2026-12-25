import Foundation
import SwiftUI

/// User-configurable settings persisted in UserDefaults.
@MainActor
final class AppConfig: ObservableObject {
    /// Tailscale HTTPS URL of the bookq server, e.g. https://bookq.tail-xxx.ts.net
    @AppStorage("serverURL") var serverURLString: String = ""

    /// Page image source. false = `/view/` (server-normalized, decode-fast —
    /// matches the web reader). true = `/image/` (original bytes).
    @AppStorage("originalImages") var originalImages: Bool = false

    /// Browse layout preference.
    @AppStorage("browseLayout") var browseLayout: String = LayoutMode.tile.rawValue

    enum LayoutMode: String, CaseIterable {
        case tile, list, card
    }

    var layoutMode: LayoutMode {
        get { LayoutMode(rawValue: browseLayout) ?? .tile }
        set { browseLayout = newValue.rawValue }
    }

    var baseURL: URL? {
        let s = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let candidate = s.contains("://") ? s : "https://\(s)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme, scheme.hasPrefix("http"),
              let host = url.host else { return nil }
        // Bearer tokens go out on every request — plaintext http is only
        // acceptable for loopback dev servers, never a remote host.
        if scheme == "http", !Self.isLoopback(host) {
            #if BOOKQ_PERF
            // The throwaway perf harness measures over a LAN forwarder that
            // intentionally does not terminate TLS, and its only credential is
            // the fixture server's test token. RFC1918/link-local/ULA hosts
            // are therefore acceptable in this build variant only — production
            // builds keep the loopback-only rule unchanged.
            if !Self.isPrivateLAN(host) { return nil }
            #else
            return nil
            #endif
        }
        return url
    }

    /// localhost / 127.* / ::1 — the only hosts allowed over http.
    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return h == "localhost" || h.hasSuffix(".localhost")
            || h.hasPrefix("127.") || h == "::1"
    }

    /// RFC1918 v4, v4 link-local, v6 ULA / link-local — private networks where
    /// plaintext measurement traffic never leaves the LAN.
    static func isPrivateLAN(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.hasPrefix("10.") || h.hasPrefix("192.168.") || h.hasPrefix("169.254.") { return true }
        if h.hasPrefix("172.") {
            let parts = h.split(separator: ".")
            if parts.count > 1, let second = Int(parts[1]), (16...31).contains(second) { return true }
        }
        return h.hasPrefix("fc") || h.hasPrefix("fd") || h.hasPrefix("fe80")
    }
}
