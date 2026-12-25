import Foundation

/// A path in the library, exactly as the server spells it.
///
/// `String` treats "が" written as one scalar and as two as the same text;
/// the server compares bytes, so two such folders are two different books.
/// Everything that names a book, a part or a page goes through this type.
public struct LibraryPath: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public let raw: String

    public init(_ raw: String) { self.raw = raw }

    public init(from decoder: any Decoder) throws {
        raw = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(raw)
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.raw.utf8.elementsEqual(b.raw.utf8)
    }

    public static func < (a: Self, b: Self) -> Bool {
        a.raw.utf8.lexicographicallyPrecedes(b.raw.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        var s = raw
        s.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    public var description: String { raw }

    public func child(_ name: String) -> LibraryPath { LibraryPath("\(raw)/\(name)") }

    /// The folders and files it lies in, the nearest first.
    public var ancestors: some Sequence<LibraryPath> {
        sequence(state: raw.utf8[...]) { rest -> LibraryPath? in
            guard let i = rest.lastIndex(of: UInt8(ascii: "/")) else { return nil }
            rest = rest[..<i]
            return LibraryPath(String(rest) ?? "")
        }
    }

    /// The folder of the library that it lies in, or is. Folders are hidden by
    /// these.
    public var root: LibraryPath {
        raw.utf8.firstIndex(of: UInt8(ascii: "/")).map { LibraryPath(String(raw[..<$0])) } ?? self
    }

    /// Percent-encoded per segment, byte for byte what `encodeURIComponent`
    /// gives the web client: the server and every cache match on the URL.
    public var urlPath: String {
        var out = ""
        out.reserveCapacity(raw.utf8.count * 2)
        for b in raw.utf8 {
            switch b {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"):
                out.unicodeScalars.append(Unicode.Scalar(b))
            case UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "!"),
                 UInt8(ascii: "~"), UInt8(ascii: "*"), UInt8(ascii: "'"), UInt8(ascii: "("),
                 UInt8(ascii: ")"), UInt8(ascii: "/"):
                out.unicodeScalars.append(Unicode.Scalar(b))
            default:
                let hex = Array("0123456789ABCDEF")
                out.append("%")
                out.append(hex[Int(b >> 4)])
                out.append(hex[Int(b & 15)])
            }
        }
        return out
    }
}
