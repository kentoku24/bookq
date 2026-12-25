import CryptoKit
import Darwin
import Foundation

/// Raw-byte cache for fetched images:
/// `<root>/<first 16 hex of sha256(scope)>/<sha256(url.absoluteString)>`.
///
/// Bytes, not bitmaps: a page is decoded at whatever size the requester
/// needs, so the encoded original is the only form worth keeping. Scoped
/// per host|account like the offline store, so a server or account switch
/// can never serve another scope's pages.
///
/// Each file carries the server's ETag and the time its bytes were last
/// confirmed current, as extended attributes of the file itself. They
/// travel with the inode: a replacement (temp file + rename) swaps bytes
/// and metadata in one step, and a read takes both from one open file, so
/// bytes are never paired with another version's ETag.
///
/// Every member does synchronous file I/O or hashing — call them only
/// from a detached task, never from the main actor or `ImagePipeline`'s
/// own executor.
struct ImageDiskCache: Sendable {
    /// Cached bytes and what is known about their freshness.
    struct Entry: Sendable {
        let data: Data
        /// The server's ETag for these bytes; nil when it sent none.
        let etag: String?
        /// When the bytes were fetched or last confirmed by a 304; nil
        /// when unknown.
        let validatedAt: Date?
    }

    private static let etagAttribute = "dev.bookq.image.etag"
    private static let validatedAttribute = "dev.bookq.image.validated"

    let directory: URL

    init(root: URL, scope: String) {
        let scopeDir = String(Self.sha256Hex(scope).prefix(16))
        directory = root.appending(path: scopeDir, directoryHint: .isDirectory)
    }

    func fileURL(for url: URL) -> URL {
        directory.appending(path: Self.sha256Hex(url.absoluteString),
                            directoryHint: .notDirectory)
    }

    /// Cached bytes (memory-mapped) with their metadata, or nil. A hit
    /// refreshes the file's modification date — `trim` evicts by that
    /// date, so this is the LRU "use" signal.
    ///
    /// Mapping is safe because no file here is ever rewritten in place:
    /// writes rename a new file over the name and removals unlink, so a
    /// mapped inode keeps its bytes for as long as the `Data` lives.
    func read(_ url: URL) -> Entry? {
        let fd = open(fileURL(for: url).path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let data = Self.mapContents(of: fd) else { return nil }
        let etag = Self.attribute(Self.etagAttribute, of: fd)
            .map { String(decoding: $0, as: UTF8.self) }
        let validatedAt = Self.attribute(Self.validatedAttribute, of: fd)
            .flatMap { TimeInterval(String(decoding: $0, as: UTF8.self)) }
            .map { Date(timeIntervalSince1970: $0) }
        _ = futimes(fd, nil)
        return Entry(data: data, etag: etag, validatedAt: validatedAt)
    }

    /// Writes `data` with its metadata to a temp file beside its final
    /// name, then renames it into place — so a crash or a concurrent read
    /// never sees a half-written image, nor new bytes with an old ETag.
    /// The rename happens under `gate` and only while `generation`
    /// (captured before the bytes were fetched) is current: a write
    /// issued before a clear never reappears after it. False when nothing
    /// was stored.
    @discardableResult
    func write(_ data: Data, etag: String?, validatedAt: Date, for url: URL,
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
        // Metadata is best effort: bytes stored without it are simply
        // never revalidated, which is what every entry did before.
        Self.setAttribute(Self.validatedAttribute, Self.encode(validatedAt), path: temp.path)
        if let etag {
            Self.setAttribute(Self.etagAttribute, Data(etag.utf8), path: temp.path)
        }
        let moved = gate.ifCurrent(generation) {
            rename(temp.path, final.path) == 0
        } ?? false
        if !moved { try? fm.removeItem(at: temp) }
        return moved
    }

    /// A 304: the bytes are still current as of `date`. Only the stamp
    /// changes (the bytes and the file's LRU date stay). False when the
    /// entry is gone or a clear moved past `generation`.
    @discardableResult
    func markValidated(_ url: URL, at date: Date,
                       generation: UInt64, gate: ImageDiskGeneration) -> Bool {
        let path = fileURL(for: url).path
        return gate.ifCurrent(generation) {
            Self.setAttribute(Self.validatedAttribute, Self.encode(date), path: path)
        } ?? false
    }

    /// Drops one entry — bytes the server replaced but whose replacement
    /// could not be stored, so the next load fetches anew instead of
    /// serving them again.
    @discardableResult
    func remove(_ url: URL, generation: UInt64, gate: ImageDiskGeneration) -> Bool {
        let path = fileURL(for: url).path
        return gate.ifCurrent(generation) { unlink(path) == 0 } ?? false
    }

    /// Drops the entry only while it still holds exactly `expected` — the
    /// bytes a decode just failed on. A revalidation may have replaced
    /// them with good bytes since they were read; those stay. Every write
    /// and stamp goes through `gate`, so comparing and unlinking under it
    /// cannot interleave with a replacement. False when nothing was
    /// removed (other bytes, no entry, or a clear moved past `generation`).
    @discardableResult
    func removeIfUnchanged(_ url: URL, expected: Data,
                           generation: UInt64, gate: ImageDiskGeneration) -> Bool {
        let path = fileURL(for: url).path
        return gate.ifCurrent(generation) {
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            guard let current = Self.mapContents(of: fd), current == expected else {
                return false
            }
            return unlink(path) == 0
        } ?? false
    }

    // MARK: - File primitives

    /// The whole file behind `fd`, memory-mapped; nil when empty or the
    /// mapping fails (the caller treats that as a miss).
    private static func mapContents(of fd: Int32) -> Data? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return nil }
        let size = Int(info.st_size)
        guard let base = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0),
              base != UnsafeMutableRawPointer(bitPattern: -1) else { return nil }
        return Data(bytesNoCopy: base, count: size, deallocator: .custom { pointer, count in
            _ = munmap(pointer, count)
        })
    }

    private static func attribute(_ name: String, of fd: Int32) -> Data? {
        let size = fgetxattr(fd, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var value = Data(count: size)
        let read = value.withUnsafeMutableBytes {
            fgetxattr(fd, name, $0.baseAddress, size, 0, 0)
        }
        return read == size ? value : nil
    }

    @discardableResult
    private static func setAttribute(_ name: String, _ value: Data, path: String) -> Bool {
        value.withUnsafeBytes {
            setxattr(path, name, $0.baseAddress, value.count, 0, 0)
        } == 0
    }

    private static func encode(_ date: Date) -> Data {
        Data(String(date.timeIntervalSince1970).utf8)
    }


    // MARK: - Whole-cache maintenance (all scopes under root)

    private struct FileRecord {
        var url: URL
        var bytes: Int64
        var modified: Date
        /// The file as listed: a later file at the same path (written
        /// after a clear, or a revalidation's replacement) is another one.
        var inode: UInt64
        var device: Int32
    }

    /// Every regular file under `root`, across all scope directories.
    /// `nextObject()` instead of `for-in`: the enumerator's iterator is
    /// unavailable from async contexts, and this keeps the helper usable
    /// from any of them.
    private static func entries(under root: URL) -> [FileRecord] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey,
                                      .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        var out: [FileRecord] = []
        let keySet = Set(keys)
        while let item = walker.nextObject() as? URL {
            guard let values = try? item.resourceValues(forKeys: keySet),
                  values.isRegularFile == true else { continue }
            let bytes = Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            var info = Darwin.stat()
            guard lstat(item.path, &info) == 0 else { continue }
            out.append(FileRecord(url: item, bytes: bytes,
                                  modified: values.contentModificationDate ?? .distantPast,
                                  inode: UInt64(info.st_ino), device: info.st_dev))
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
    ///
    /// Each delete runs under `gate`, like every write: a clear since the
    /// listing ends the trim (the listed paths may hold files written after
    /// the clear), and a file replaced at its path since the listing (a
    /// revalidation's new bytes) is not the one listed, so it stays.
    /// `willRemove` runs before each delete, for tests only.
    static func trim(root: URL, limit: Int64, targetFraction: Double,
                     gate: ImageDiskGeneration, willRemove: ((URL) -> Void)? = nil) {
        let generation = gate.current
        var items = entries(under: root)
        var total = items.reduce(0) { $0 + $1.bytes }
        guard total > limit else { return }
        let target = Int64(Double(limit) * targetFraction)
        items.sort { $0.modified < $1.modified }
        var index = 0
        while total > target, index < items.count {
            let item = items[index]
            index += 1
            willRemove?(item.url)
            let removed = gate.ifCurrent(generation) { () -> Bool in
                var info = Darwin.stat()
                guard lstat(item.url.path, &info) == 0, UInt64(info.st_ino) == item.inode,
                      info.st_dev == item.device else { return false }
                return unlink(item.url.path) == 0
            }
            guard let removed else { return }   // cleared since the listing
            if removed { total -= item.bytes }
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
