import Foundation

/// Byte-exact identity for a server path.
///
/// Swift `String` equality follows Unicode canonical equivalence, so an
/// NFC spelling and an NFD spelling of the same visible name compare
/// equal. The Linux server treats them as distinct directories. Using
/// this key for in-memory indexes and diffable identifiers keeps those
/// paths separate without changing the wire/persistence string format.
public struct BrowsePathKey: Hashable, Sendable {
    public let rawValue: String
    private let bytes: [UInt8]

    public init(_ rawValue: String) {
        self.rawValue = rawValue
        self.bytes = Array(rawValue.utf8)
    }

    public static func == (lhs: BrowsePathKey, rhs: BrowsePathKey) -> Bool {
        lhs.bytes == rhs.bytes
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(bytes)
    }

    /// Byte-exact check for `self == path` or `self` being a descendant
    /// (`path + "/"`). `path.isEmpty` matches every path as an ancestor
    /// root, mirroring the previous `key == "" || key.hasPrefix("/")`
    /// callers that special-cased root records themselves.
    public func isSameOrDescendant(of path: String) -> Bool {
        let prefix = Array(path.utf8)
        if bytes == prefix { return true }
        guard bytes.count > prefix.count, bytes.starts(with: prefix) else {
            return false
        }
        return bytes[prefix.count] == 0x2F // "/"
    }

    /// Stable, platform-independent diffable identifier that cannot
    /// collide through Unicode canonical equivalence.
    public static func stableID(prefix: String, path: String) -> String {
        let b64 = Data(path.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(prefix):\(b64)"
    }
}
