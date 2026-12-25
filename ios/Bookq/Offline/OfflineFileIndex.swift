import BookqCore
import Foundation
import os

/// Thread-safe snapshot of what resolving a downloaded page needs: the
/// recorded leaf folders (each with the names it saved under their
/// fixed-length file name, `LeafRecord.hashedNames`) and the current
/// scope's root. `OfflineStore` (main actor) republishes it whenever its
/// records or scope change; the image pipeline reads it from its own
/// executor, so a cover or page load never waits on the main actor or
/// touches the file system there.
final class OfflineFileIndex: Sendable {
    private struct State: Sendable {
        var scopedRoot: URL?
        var leaves: ServerPathMap<ServerPathSet>
    }

    private let state = OSAllocatedUnfairLock(initialState: State(scopedRoot: nil, leaves: [:]))

    func update(root: URL, leaves: ServerPathMap<ServerPathSet>) {
        state.withLock { $0 = State(scopedRoot: root, leaves: leaves) }
    }

    /// Where a downloaded copy of `url` would be, or nil for a URL that is
    /// not a page/thumbnail URL. The file may not exist: the caller reads
    /// it off the main thread and falls through on a miss.
    func candidateFile(for url: URL) -> URL? {
        let snapshot = state.withLock { $0 }
        guard let root = snapshot.scopedRoot else { return nil }
        return OfflineStore.candidateFile(remoteURL: url, leaves: snapshot.leaves,
                                          scopedRoot: root)
    }
}
