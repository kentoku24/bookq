import Foundation

/// ASCII persistence key for server paths. Swift `String` dictionary keys
/// use Unicode canonical equality, while the library server treats paths as
/// exact UTF-8 byte sequences. Persisted path-keyed state therefore stores a
/// base64 encoding of the original bytes and decodes it back to the exact
/// server path whenever it is shown or sent on the wire.
public enum ServerPathEncoding {
    public static let keyPrefix = "u8:"

    public static func key(for path: String) -> String {
        keyPrefix + Data(path.utf8).base64EncodedString()
    }

    public static func path(forKey key: String) -> String? {
        guard key.hasPrefix(keyPrefix) else { return nil }
        let encoded = String(key.dropFirst(keyPrefix.count))
        guard let data = Data(base64Encoded: encoded),
              let path = String(data: data, encoding: .utf8) else { return nil }
        return path
    }
}
