import CryptoKit
import Foundation

/// Canonical JSON serialization matching Python's
/// `json.dumps(obj, ensure_ascii=True, sort_keys=True, separators=(",",":"))`
/// — the byte-exact encoding `manifest_digest` is computed over
/// (rust/viewer-rs/src/reader_sync/catalog.rs). Rules:
///   - object keys sorted by code point (ASCII keys in practice)
///   - compact separators, no whitespace
///   - `"` `\` and control chars escaped (\b \f \n \r \t short forms)
///   - every char outside 0x20...0x7E emitted as `\uXXXX` per UTF-16 code
///     unit — astral chars become surrogate-pair escapes, lowercase hex
public enum CanonicalJSON {

    /// Serialize a JSONSerialization-parsed value canonically.
    public static func encode(_ value: Any) -> String {
        var out = ""
        write(value, into: &out)
        return out
    }

    private static func write(_ v: Any, into out: inout String) {
        switch v {
        case is NSNull:
            out += "null"
        case let n as NSNumber:
            // Bool-vs-number: JSON `true` must encode as `true`, never
            // `1` (and NSNumber(1) never as `true`).
            if isBoolValue(v) {
                out += n.boolValue ? "true" : "false"
                break
            }
            let d = n.doubleValue
            if d == d.rounded() && abs(d) < 1e15 {
                out += String(Int64(d))
            } else {
                out += String(d)
            }
        case let b as Bool:
            out += b ? "true" : "false"
        case let s as String:
            writeString(s, into: &out)
        case let a as [Any]:
            out += "["
            for (i, e) in a.enumerated() {
                if i > 0 { out += "," }
                write(e, into: &out)
            }
            out += "]"
        case let d as [String: Any]:
            out += "{"
            for (i, k) in d.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                writeString(k, into: &out)
                out += ":"
                // k comes from d.keys, so the subscript is never nil —
                // unwrap here: passing the Optional through `as Any`
                // would hide the dynamic type (e.g. Bool) from isBoolValue.
                write(d[k]!, into: &out)
            }
            out += "}"
        default:
            // JSONSerialization dictionaries arrive as NSDictionary
            if let d = v as? NSDictionary {
                var mapped: [String: Any] = [:]
                for (k, val) in d {
                    if let ks = k as? String { mapped[ks] = val }
                }
                write(mapped, into: &out)
            } else if let a = v as? NSArray {
                write(a.map { $0 }, into: &out)
            } else {
                out += "null"
            }
        }
    }

    /// True for native Swift `Bool` and `__NSCFBoolean` (parsed JSON
    /// booleans, `NSNumber(value: Bool)`) — false for numeric NSNumbers,
    /// which bridge to `Bool` but must encode as numbers.
    private static func isBoolValue(_ v: Any) -> Bool {
        if type(of: v) == Bool.self { return true }
        return String(describing: type(of: v)).contains("Boolean")
    }

    private static let hex = Array("0123456789abcdef".unicodeScalars)

    private static func writeString(_ s: String, into out: inout String) {
        out += "\""
        for unit in s.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x20...0x7E:
                out += String(UnicodeScalar(unit)!)
            default:
                out += "\\u"
                for shift in [12, 8, 4, 0] { out.unicodeScalars.append(hex[Int(unit >> shift & 0xF)]) }
            }
        }
        out += "\""
    }

    /// sha256 of the canonical encoding of the manifest's content keys —
    /// catalog.manifest_digest. `obj` is the full parsed manifest.
    public static func manifestDigest(_ obj: [String: Any]) -> String? {
        let keys = ["v", "folder", "offset", "chapters", "pageRefs", "spreadTable"]
        var content: [String: Any] = [:]
        for k in keys {
            guard let v = obj[k] else { return nil }
            content[k] = v
        }
        let canon = encode(content)
        let digest = SHA256.hash(data: Data(canon.utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }
}
