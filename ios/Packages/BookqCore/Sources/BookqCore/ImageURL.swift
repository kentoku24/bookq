import Foundation

/// Path encoding that mirrors `encodeURIComponent` per segment
/// (`web/static/offline-core.js` `encodePath`). Byte-exact parity with the
/// web client's URLs is required (cache keys / server path matching). The
/// composed path is split on "/" — flattened names like "parent/child"
/// naturally become two segments, exactly as the JS encodePath does.
public enum ImageURL {
    /// JS encodeURIComponent character class: everything except
    /// A-Z a-z 0-9 - _ . ! ~ * ' ( ) gets percent-encoded.
    public static let unreserved: CharacterSet = {
        var s = CharacterSet.alphanumerics
        s.insert(charactersIn: "-_.!~*'()")
        return s
    }()

    /// Encode one path segment like JS `encodeURIComponent`.
    public static func encodeSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: unreserved) ?? segment
    }

    /// Per-segment encode of a composed path (`/` stays a separator).
    /// Split at every "/" byte, like JS `split("/")`: `components(separatedBy:)`
    /// skips a "/" that a combining mark follows (the pair is one grapheme)
    /// and would encode it as "%2F" inside a segment. Segment bytes pass
    /// through unchanged — `addingPercentEncoding` escapes the UTF-8 bytes
    /// as stored, so NFC and NFD names stay distinct URLs.
    public static func encodePath(_ path: String) -> String {
        ServerPath.components(path).map(encodeSegment).joined(separator: "/")
    }
}
