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

    /// Writes `data` to a temp file beside its final name, then renames it
    /// into place — so a crash or a concurrent read never sees a
    /// half-written image. The rename happens under `gate` and only while
    /// `generation` (captured before the bytes were fetched) is current:
    /// a write issued before a clear never reappears after it. False when
    /// nothing was stored.
    @discardableResult
    func write(_ data: Data, for url: URL,
               generation: UInt64, gate: ImageDiskGeneration) -> Bool {
        // Cheap early exit; the authoritative check is at the rename.
        guard gate.current == generation else { return false }
        let fm = FileManager.default
        let final = fileURL(for: url)
        // Not hidden: a temp file orphaned by a crash still counts toward
        // the size and ages out through `trim` like any other entry.
        let temp = directory.appending(
            path: final.lastPathComponent + ".tmp-" + UUID().uuidString,
            directoryHint: .notDirectory)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: temp)
        } catch {
            try? fm.removeItem(at: temp)
            return false
        }
        let moved = gate.ifCurrent(generation) {
            rename(temp.path, final.path) == 0
        } ?? false
        if !moved { try? fm.removeItem(at: temp) }
        return moved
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

    /// Infix of a cleared root's sibling: `<root>.trash-<uuid>`.
    static let trashInfix = ".trash-"

    /// Empties the cache of every scope. Under `gate` the generation is
    /// bumped (writes issued before this are dropped) and the root is
    /// renamed to a `<root>.trash-<uuid>` sibling — atomic, so from that
    /// instant readers find nothing; the trash is then deleted. A clear
    /// cut short (the app killed mid-delete) leaves only trash, which
    /// `purgeTrash` finishes on the next launch: a half-deleted root is
    /// never read.
    static func clear(root: URL, gate: ImageDiskGeneration) {
        gate.advance {
            let fm = FileManager.default
            guard fm.fileExists(atPath: root.path) else { return }
            let trash = root.deletingLastPathComponent().appending(
                path: root.lastPathComponent + trashInfix + UUID().uuidString,
                directoryHint: .isDirectory)
            if rename(root.path, trash.path) != 0 {
                // Renaming a sibling on the same volume is not expected to
                // fail; if it does, delete in place — still under the
                // lock, so no write can land in between.
                try? fm.removeItem(at: root)
            }
        }
        purgeTrash(root: root)
    }

    /// Deletes every `<root>.trash-*` sibling: what an earlier clear
    /// moved aside and did not get to delete.
    static func purgeTrash(root: URL) {
        let fm = FileManager.default
        let prefix = root.lastPathComponent + trashInfix
        let siblings = (try? fm.contentsOfDirectory(
            at: root.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        for item in siblings where item.lastPathComponent.hasPrefix(prefix) {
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

/// Generation of the disk cache, bumped by every clear. A write carries
/// the generation it was issued under, and lands only while that is still
/// current. The check and the final rename run under the same lock as the
/// clear's bump and root rename, so each write lands wholly before a clear
/// (and is cleared with the rest) or is dropped.
///
/// An `NSLock` rather than an unfair lock: the critical sections are file
/// system calls, and only background tasks ever take it.
final class ImageDiskGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var current: UInt64 { lock.withLock { value } }

    /// Runs `body` under the lock if `generation` is still current; nil
    /// (and `body` not run) once a clear moved past it.
    func ifCurrent<T>(_ generation: UInt64, _ body: () -> T) -> T? {
        lock.withLock { value == generation ? body() : nil }
    }

    /// Bumps the generation and runs `body` under the same lock.
    func advance(_ body: () -> Void) {
        lock.withLock {
            value &+= 1
            body()
        }
    }
}
