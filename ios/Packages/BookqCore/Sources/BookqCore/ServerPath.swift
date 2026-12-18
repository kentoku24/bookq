import Foundation

/// Server paths are byte strings.
///
/// viewer-rs reads directory names as raw bytes and serves
/// `/image/<path>` by joining the decoded bytes onto the library root, so
/// two folder names that differ only in Unicode normalization — NFC "ガ"
/// and NFD "カ" + U+3099, typical of a library copied from a Mac onto the
/// Linux server — are two different folders there.
///
/// Swift's `String` compares by canonical equivalence: `==`, `hashValue`,
/// `hasPrefix`, and so every `[String: …]` / `Set<String>` keyed by a
/// server path, fold those two folders into one entry (and a diffable
/// snapshot treats them as one item). Everything that keys or compares
/// server paths goes through this file instead:
///
/// - `ServerPath.same` / `isDescendant` / `relative` compare UTF-8 bytes.
/// - `ServerPathKey`, `ServerPathMap`, `ServerPathSet` hash and compare
///   the UTF-8 bytes while handing the original path back unchanged.
/// - `ServerPath.key` turns a path into an ASCII string whose `==` is byte
///   equality, for places that need a plain `String`: persisted keys, item
///   and transition ids, dedup keys.
///
/// Deliberately not used for hidden roots: `VisibilityStore` folds NFC and
/// case on purpose (web `visibility.js` parity — a hidden root hides every
/// spelling of itself).
public enum ServerPath {
    private static let slash = UInt8(ascii: "/")

    /// Byte equality.
    public static func same(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    /// `path` starts with `ancestor + "/"` (bytes). An empty `ancestor`
    /// therefore matches only paths that start with "/", exactly like the
    /// `hasPrefix(ancestor + "/")` it replaces.
    public static func isDescendant(_ path: String, of ancestor: String) -> Bool {
        relativeRange(path, under: ancestor) != nil
    }

    /// `path` is `ancestor` itself or lies under it.
    public static func isSameOrDescendant(_ path: String, of ancestor: String) -> Bool {
        same(path, ancestor) || isDescendant(path, of: ancestor)
    }

    /// What follows `ancestor + "/"` in `path`, or nil when `path` is not
    /// under it. Cut on bytes, so a combining mark right after the "/"
    /// stays in the result (a `Character`-based `dropFirst` would eat it).
    public static func relative(_ path: String, under ancestor: String) -> String? {
        guard let start = relativeRange(path, under: ancestor) else { return nil }
        return String(decoding: path.utf8[start...], as: UTF8.self)
    }

    private static func relativeRange(_ path: String, under ancestor: String) -> String.UTF8View.Index? {
        let p = path.utf8, a = ancestor.utf8
        guard p.count > a.count, p.starts(with: a) else { return nil }
        let sep = p.index(p.startIndex, offsetBy: a.count)
        guard p[sep] == slash else { return nil }
        return p.index(after: sep)
    }

    /// Everything before the last "/" ("" when there is none).
    public static func parent(of path: String) -> String {
        let u = path.utf8
        guard let i = u.lastIndex(of: slash) else { return "" }
        return String(decoding: u[..<i], as: UTF8.self)
    }

    /// Every proper prefix of `path` that ends right before a "/", shortest
    /// first ("a/b/c" → ["a", "a/b"]).
    public static func ancestors(of path: String) -> [String] {
        let u = path.utf8
        var out: [String] = []
        var i = u.startIndex
        while i != u.endIndex {
            if u[i] == slash { out.append(String(decoding: u[..<i], as: UTF8.self)) }
            i = u.index(after: i)
        }
        return out
    }

    /// `path` split at every "/" byte. A `Character` split misses a "/"
    /// followed by a combining mark (the two form one grapheme), and so
    /// does `components(separatedBy:)`; JavaScript's `split("/")` does not.
    public static func components(_ path: String, omittingEmpty: Bool = false) -> [String] {
        path.utf8.split(separator: slash, omittingEmptySubsequences: omittingEmpty)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - ASCII identity key

    /// An ASCII string that identifies `path` byte for byte: printable
    /// ASCII other than "%" stays as is, every other byte becomes `%XX`
    /// (upper-case hex). An all-ASCII path is its own key, so ids built
    /// from it read as before ("folder|Series/vol1"). Two keys are `==`
    /// exactly when the paths have the same bytes. (Escaping only what
    /// needs it, rather than base64 of the whole path, keeps the ids and
    /// the persisted JSON readable.)
    public static func key(_ path: String) -> String {
        if path.utf8.allSatisfy(isKeySafe) { return path }
        var out: [UInt8] = []
        out.reserveCapacity(path.utf8.count * 3)
        for b in path.utf8 {
            if isKeySafe(b) {
                out.append(b)
            } else {
                out.append(UInt8(ascii: "%"))
                out.append(hexDigits[Int(b >> 4)])
                out.append(hexDigits[Int(b & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The path a `key(_:)` result stands for; nil for anything `key(_:)`
    /// could not have produced (stray "%", lower-case or needless escapes,
    /// non-ASCII, bytes that are not UTF-8).
    public static func path(forKey key: String) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(key.utf8.count)
        var it = key.utf8.makeIterator()
        while let b = it.next() {
            if b == UInt8(ascii: "%") {
                guard let hi = it.next().flatMap(hexValue),
                      let lo = it.next().flatMap(hexValue) else { return nil }
                bytes.append(hi << 4 | lo)
            } else if isKeySafe(b) {
                bytes.append(b)
            } else {
                return nil
            }
        }
        let path = String(decoding: bytes, as: UTF8.self)
        // Re-encoding must give the key back: rejects invalid UTF-8 (the
        // decoder substituted U+FFFD) and any second spelling of a path.
        return Self.key(path).utf8.elementsEqual(key.utf8) ? path : nil
    }

    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    private static func isKeySafe(_ b: UInt8) -> Bool {
        b >= 0x20 && b < 0x7F && b != UInt8(ascii: "%")
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// A server path as a dictionary/set key: equal and hashed by its UTF-8
/// bytes, never by canonical equivalence.
public struct ServerPathKey: Hashable, Sendable, CustomStringConvertible {
    public let path: String

    public init(_ path: String) {
        self.path = path
    }

    public static func == (lhs: ServerPathKey, rhs: ServerPathKey) -> Bool {
        ServerPath.same(lhs.path, rhs.path)
    }

    public func hash(into hasher: inout Hasher) {
        var bytes = path
        bytes.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    public var description: String { path }
}

/// `[String: Value]` keyed by server path bytes. Reads like a dictionary
/// (`map[path]`, `for (path, value) in map`, `[:]`), but NFC and NFD
/// spellings of a folder stay two entries.
public struct ServerPathMap<Value> {
    private var storage: [ServerPathKey: Value]

    public init() {
        storage = [:]
    }

    public subscript(_ path: String) -> Value? {
        get { storage[ServerPathKey(path)] }
        set { storage[ServerPathKey(path)] = newValue }
    }

    public subscript(_ path: String, default defaultValue: @autoclosure () -> Value) -> Value {
        get { storage[ServerPathKey(path)] ?? defaultValue() }
        set { storage[ServerPathKey(path)] = newValue }
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    /// The paths, as stored (unordered).
    public var keys: [String] { storage.keys.map(\.path) }
    public var values: [Value] { Array(storage.values) }

    public func contains(path: String) -> Bool {
        storage[ServerPathKey(path)] != nil
    }

    @discardableResult
    public mutating func removeValue(forKey path: String) -> Value? {
        storage.removeValue(forKey: ServerPathKey(path))
    }
}

extension ServerPathMap: Sequence {
    public typealias Element = (key: String, value: Value)

    public struct Iterator: IteratorProtocol {
        fileprivate var base: Dictionary<ServerPathKey, Value>.Iterator

        public mutating func next() -> (key: String, value: Value)? {
            base.next().map { (key: $0.key.path, value: $0.value) }
        }
    }

    public func makeIterator() -> Iterator {
        Iterator(base: storage.makeIterator())
    }

    public var underestimatedCount: Int { storage.count }
}

extension ServerPathMap: ExpressibleByDictionaryLiteral {
    /// A repeated path keeps the last value (a `Dictionary` literal traps).
    public init(dictionaryLiteral elements: (String, Value)...) {
        storage = [:]
        for (path, value) in elements { storage[ServerPathKey(path)] = value }
    }
}

extension ServerPathMap: Equatable where Value: Equatable {}
extension ServerPathMap: Sendable where Value: Sendable {}

/// `Set<String>` of server paths compared by bytes.
public struct ServerPathSet: Equatable, Sendable {
    private var storage: Set<ServerPathKey>

    public init() {
        storage = []
    }

    public init<S: Sequence>(_ paths: S) where S.Element == String {
        storage = Set(paths.lazy.map(ServerPathKey.init))
    }

    public func contains(_ path: String) -> Bool {
        storage.contains(ServerPathKey(path))
    }

    /// True when `path` was not in the set yet.
    @discardableResult
    public mutating func insert(_ path: String) -> Bool {
        storage.insert(ServerPathKey(path)).inserted
    }

    @discardableResult
    public mutating func remove(_ path: String) -> String? {
        storage.remove(ServerPathKey(path))?.path
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
}

extension ServerPathSet: Sequence {
    public struct Iterator: IteratorProtocol {
        fileprivate var base: Set<ServerPathKey>.Iterator

        public mutating func next() -> String? { base.next()?.path }
    }

    public func makeIterator() -> Iterator {
        Iterator(base: storage.makeIterator())
    }

    public var underestimatedCount: Int { storage.count }
}

extension ServerPathSet: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: String...) {
        self.init(elements)
    }
}
