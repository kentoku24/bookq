import CryptoKit
import Foundation

/// Raw-byte cache for fetched images:
/// `<root>/<first 16 hex of sha256(scope)>/<sha256(url.absoluteString)>`.
///
/// Bytes, not bitmaps: a page is decoded at whatever size the requester
/// needs, so the encoded original is the only form worth keeping. Scoped
/// per host|account like the offline store, so a server or account switch
/// can never serve another scope's pages.
///
/// Every member does synchronous file I/O or hashing — call them only
/// from a detached task, never from the main actor or `ImagePipeline`'s
/// own executor.
struct ImageDiskCache: Sendable {
    let directory: URL

    init(root: URL, scope: String) {
        let scopeDir = String(Self.sha256Hex(scope).prefix(16))
        directory = root.appending(path: scopeDir, directoryHint: .isDirectory)
    }

    func fileURL(for url: URL) -> URL {
        directory.appending(path: Self.sha256Hex(url.absoluteString),
                            directoryHint: .notDirectory)
    }

    /// Cached bytes (memory-mapped) or nil. A hit refreshes the file's
    /// modification date — `trim` evicts by that date, so this is the
    /// LRU "use" signal.
    func read(_ url: URL) -> Data? {
        let file = fileURL(for: url)
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              !data.isEmpty else { return nil }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: file.path)
        return data
    }

    /// Atomic write (temp file + rename) so a crash or a concurrent read
    /// never sees a half-written image.
    @discardableResult
    func write(_ data: Data, for url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL(for: url), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Whole-cache maintenance (all scopes under root)

    private struct Entry {
        var url: URL
        var bytes: Int64
        var modified: Date
    }

    /// Every regular file under `root`, across all scope directories.
    /// `nextObject()` instead of `for-in`: the enumerator's iterator is
    /// unavailable from async contexts, and this keeps the helper usable
    /// from any of them.
    private static func entries(under root: URL) -> [Entry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey,
                                      .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        var out: [Entry] = []
        let keySet = Set(keys)
        while let item = walker.nextObject() as? URL {
            guard let values = try? item.resourceValues(forKeys: keySet),
                  values.isRegularFile == true else { continue }
            let bytes = Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            out.append(Entry(url: item, bytes: bytes,
                             modified: values.contentModificationDate ?? .distantPast))
        }
        return out
    }

    /// Bytes on disk for every scope under `root`.
    static func totalSize(root: URL) -> Int64 {
        entries(under: root).reduce(0) { $0 + $1.bytes }
    }

    /// When the whole cache exceeds `limit`, delete least-recently-used
    /// files until it is at or below `limit * targetFraction` (headroom so
    /// the very next write does not trigger another full scan).
    static func trim(root: URL, limit: Int64, targetFraction: Double) {
        var items = entries(under: root)
        var total = items.reduce(0) { $0 + $1.bytes }
        guard total > limit else { return }
        let target = Int64(Double(limit) * targetFraction)
        items.sort { $0.modified < $1.modified }
        var index = 0
        while total > target, index < items.count {
            let item = items[index]
            index += 1
            if (try? FileManager.default.removeItem(at: item.url)) != nil {
                total -= item.bytes
            }
        }
    }

    /// Empties `root` (every scope) but keeps the root directory itself.
    static func removeAll(root: URL) {
        let fm = FileManager.default
        for item in (try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: item)
        }
    }

    // MARK: - Hashing

    private static let hexDigits = Array("0123456789abcdef".utf8)

    static func sha256Hex(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        var out: [UInt8] = []
        out.reserveCapacity(SHA256.byteCount * 2)
        for byte in digest {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
