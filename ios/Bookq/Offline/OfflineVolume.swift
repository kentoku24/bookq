import BookqCore
import Foundation

/// A volume to save: its pages as the library lists them, and where each of
/// them goes.
struct OfflineVolume: Sendable {
    let leaf: String
    let names: [String]
    /// Nobody asked for it (`OfflineStore.LeafRecord.automatic`).
    let isAutomatic: Bool
    /// `OfflineStore.LeafRecord.hashedNames`.
    let hashedNames: [String]
    private let hashed: ServerPathSet

    init(leaf: String, names: [String], isAutomatic: Bool) {
        self.leaf = leaf
        self.names = names
        self.isAutomatic = isAutomatic
        hashedNames = OfflineStorageName.normalizationTwins(names)
        hashed = ServerPathSet(hashedNames)
    }

    /// The same volume, asked for by the user.
    var asDownload: OfflineVolume {
        isAutomatic ? OfflineVolume(leaf: leaf, names: names, isAutomatic: false) : self
    }

    /// Where page `name` is kept in a scope's directory.
    func file(_ name: String, in scopedRoot: URL) -> URL {
        OfflineStore.fileURL(folder: leaf, name: name, hashed: hashed.contains(name),
                             in: scopedRoot)
    }

    /// The pages that are there, with their sizes. Reads the file system.
    func saved(in scopedRoot: URL) -> ServerPathMap<Int64> {
        var out: ServerPathMap<Int64> = [:]
        for name in names {
            out[name] = (try? file(name, in: scopedRoot)
                .resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        }
        return out
    }
}

extension OfflineVolume: Codable {
    private enum CodingKeys: CodingKey { case leaf, names, isAutomatic }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(leaf: try values.decode(String.self, forKey: .leaf),
                  names: try values.decode([String].self, forKey: .names),
                  isAutomatic: try values.decode(Bool.self, forKey: .isAutomatic))
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(leaf, forKey: .leaf)
        try values.encode(names, forKey: .names)
        try values.encode(isAutomatic, forKey: .isAutomatic)
    }
}
