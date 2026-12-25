import BookqCore
import Foundation

/// What the app that this one replaced left on the device.
///
/// Its files, settings and tokens are of no use here and are deleted. The
/// positions wait until the person who read them is signed in. This file and
/// the three places that call it can go once every device has started this
/// version and its readers have signed in.
enum Leftovers {
    private static let positions = "bookq_progress_v1"

    /// The server it was connected to. A launch argument has the same name.
    @MainActor
    static func address(in defaults: UserDefaults) -> URL? {
        guard defaults.volatileDomain(forName: UserDefaults.argumentDomain)["serverURL"] == nil else { return nil }
        return defaults.string(forKey: "serverURL").flatMap(Preferences.serverURL)
    }

    /// Downloads can take gigabytes and a while. Whatever is still there when
    /// the app ends goes with the next start.
    static func clear(_ defaults: UserDefaults, documents: URL, support: URL) {
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("bookq.pairSync.v1") || ["serverURL", "originalImages", "browseLayout"].contains(key) {
            defaults.removeObject(forKey: key)
        }
        KeychainStore.delete(account: "native-token-pair")
        let files = FileManager.default
        for f in (try? files.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent == "visibility" || f.lastPathComponent.hasPrefix("tree-") && f.pathExtension == "json" {
            try? files.removeItem(at: f)
        }
        try? files.removeItem(at: documents.appending(path: "BookqOffline"))
    }

    private struct Position: Decodable {
        var page: Int
        var total: Int
        var ts: Int
    }

    /// Take over what this person read on this server. What others read stays:
    /// they may still sign in here.
    static func takePositions(from defaults: UserDefaults, server: URL, email: String?, into store: Store) {
        guard store.isOnDisk else { return }
        let me = "\(server.host(percentEncoded: false) ?? "")|\(email ?? "anon")".lowercased()
        var keys = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix("\(positions):") && $0.dropFirst(positions.count + 1).lowercased() == me
        }
        if !keys.isEmpty {
            store.set("hadPositions", true)
        } else if email != nil, store.value("hadPositions", as: Bool.self) == nil {
            // Older still, and without a name on it. It has always gone to the
            // first to sign in who had none with a name.
            keys = [positions]
        }
        for key in keys where defaults.object(forKey: key) != nil {
            // What cannot be read now never will be.
            let found = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Position].self, from: $0) } ?? [:]
            let all = found.filter { $1.page >= 0 && $1.total > 0 && $1.ts >= 0 }
                .map { Reading(part: LibraryPath($0), page: $1.page, total: $1.total, ts: $1.ts) }
            guard store.adopt(all, sent: false) else { return }
            defaults.removeObject(forKey: key)
        }
    }
}
