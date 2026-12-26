import Foundation

/// Picks the book to open as soon as the app reaches `.ready` at launch —
/// from the positions, tree and hidden-root snapshot already on the device,
/// without waiting for the server.
///
/// A candidate is a record with a known length (`total > 0`) that is not
/// finished (including the final two-page spread, see
/// `ReadingProgressMath.isFinished`), is not hidden, still exists in the
/// tree under the same UTF-8 spelling, and has at least one image in every
/// chapter `ReaderWork.chapters(for:in:)` resolves. Candidates that cannot
/// be opened are skipped; the remaining newest `ts` wins, and equal times
/// compare the path's UTF-8 bytes (smaller first).
public enum ResumeOpenTarget {
    /// One local reading-position record. Mirrors the store's entry plus its
    /// path, in a pure value type so the rule lives in BookqCore.
    public struct Record: Equatable, Sendable {
        public var path: String
        public var page: Int
        public var total: Int
        public var ts: Int
        public var lastVisible: Int?

        public init(path: String, page: Int, total: Int, ts: Int,
                    lastVisible: Int? = nil) {
            self.path = path
            self.page = page
            self.total = total
            self.ts = ts
            self.lastVisible = lastVisible
        }
    }

    /// The path to open, or nil when nothing on the device can be resumed.
    public static func resolve(records: [Record], tree: [TreeNode],
                               isHidden: (String) -> Bool) -> String? {
        var best: Record?
        for record in records {
            guard record.total > 0 else { continue }
            guard !ReadingProgressMath.isFinished(
                page: record.page, total: record.total,
                lastVisible: record.lastVisible) else { continue }
            guard !isHidden(record.path) else { continue }
            // Tree lookup is byte-faithful: NFC and NFD spellings are
            // different books, and only the spelling the tree has matches.
            // The empty work path has no folder node of its own — it is
            // the root loose-image tile, whose listing sits at the tree's
            // top level and `ReaderWork.chapters` applies the same way.
            guard record.path.isEmpty
                || BrowseModel.node(at: record.path, in: tree) != nil else { continue }
            let chapters = ReaderWork.chapters(for: record.path, in: tree).list
            guard !chapters.isEmpty,
                  chapters.allSatisfy({ !$0.images.isEmpty }) else { continue }
            if let current = best {
                if record.ts > current.ts
                    || (record.ts == current.ts
                        && utf8Less(record.path, current.path)) {
                    best = record
                }
            } else {
                best = record
            }
        }
        return best?.path
    }

    /// Lexicographic comparison of UTF-8 bytes; a proper prefix sorts first.
    private static func utf8Less(_ a: String, _ b: String) -> Bool {
        let av = Array(a.utf8)
        let bv = Array(b.utf8)
        for i in 0..<min(av.count, bv.count) where av[i] != bv[i] {
            return av[i] < bv[i]
        }
        return av.count < bv.count
    }
}
