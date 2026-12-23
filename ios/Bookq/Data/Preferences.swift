import BookqCore
import CoreGraphics
import Foundation

/// How this person likes to read on this device.
@MainActor
final class Preferences {
    static let shared = Preferences()

    let changed = Signal()
    private let d = UserDefaults.standard

    enum Paper: String, CaseIterable {
        case auto, white, cream, night
        var title: String {
            switch self {
            case .auto: "自動"
            case .white: "白"
            case .cream: "生成り"
            case .night: "夜"
            }
        }
    }

    enum Pairing: String, CaseIterable {
        case auto, single, pair
        var title: String {
            switch self {
            case .auto: "自動"
            case .single: "1ページずつ"
            case .pair: "見開き"
            }
        }
    }

    enum Order: String, CaseIterable {
        case title, added, read
        var title: String {
            switch self {
            case .title: "題名"
            case .added: "届いた順"
            case .read: "読んだ順"
            }
        }
    }

    private func raw<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
        guard let s = d.string(forKey: key), let v = T(rawValue: s) else { return fallback }
        return v
    }

    private func put(_ key: String, _ value: Any) {
        d.set(value, forKey: key)
        changed.send()
    }

    var paper: Paper { get { raw("paper", .auto) } set { put("paper", newValue.rawValue) } }
    /// Darker than the screen itself goes: 0 is off, 1 is as dark as offered.
    var shade: Double { get { d.double(forKey: "shade") } set { put("shade", newValue) } }
    var trims: Bool { get { d.object(forKey: "trims") as? Bool ?? true } set { put("trims", newValue) } }
    var order: Order { get { raw("order", .title) } set { put("order", newValue.rawValue) } }
    /// Room for volumes that were not asked for by name, in GB.
    var roomGB: Int { get { d.object(forKey: "roomGB") as? Int ?? 4 } set { put("roomGB", newValue) } }

    /// Held upright and on its side are two different ways of reading.
    func pairing(wide: Bool) -> Pairing { raw(wide ? "pairingWide" : "pairingTall", .auto) }
    func setPairing(_ p: Pairing, wide: Bool) { put(wide ? "pairingWide" : "pairingTall", p.rawValue) }

    func zoom(wide: Bool) -> CGFloat {
        let z = d.double(forKey: wide ? "zoomWide" : "zoomTall")
        return z >= 1 ? z : 1
    }

    /// Not announced: the page that was pinched already shows it.
    func setZoom(_ z: CGFloat, wide: Bool) { d.set(Double(z), forKey: wide ? "zoomWide" : "zoomTall") }

    var server: URL? {
        get { d.string(forKey: "server").flatMap(Self.serverURL) }
        set { d.set(newValue?.absoluteString, forKey: "server") }
    }

    /// A usable address, or nil. Tokens go out with every request, so plain
    /// http is only for a server on this very machine.
    static func serverURL(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        guard let u = URL(string: t.contains("://") ? t : "https://\(t)"),
              let host = u.host(percentEncoded: false)?.lowercased() else { return nil }
        let here = host == "localhost" || host.hasPrefix("127.") || host == "::1"
        let scheme = u.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && here) else { return nil }
        // However it was typed, it is the same server.
        guard var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        let name = c.encodedHost?.lowercased()
        c.scheme = scheme
        c.encodedHost = name
        c.query = nil
        c.fragment = nil
        while c.path.hasSuffix("/") { c.path.removeLast() }
        return c.url
    }
}
