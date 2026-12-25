import BookqCore
import Foundation

/// Finds out which of the library's archives and PDFs cannot be opened.
///
/// The tree shows a damaged volume as an empty one, just as it shows an
/// archive without pictures and one the server cannot read at the moment
/// (`BrokenVolumes.candidates`). A volume is taken for broken only when the
/// server says so twice over: `/api/v1/works` lists it with 0 pages and
/// `/api/v1/book` answers 404.
///
/// Silence changes nothing. No volume becomes broken because the server
/// could not be asked, and one that is stays so — a tile must not turn into
/// one that opens an empty level each time a request is lost.
@MainActor
final class BrokenVolumeCheck {
    private(set) var broken: ServerPathSet = []
    /// How often `start` was called.
    private(set) var starts = 0

    private let api: BookqAPI
    /// The volumes worth asking about, as the library is now.
    private let candidates: () -> [String]
    /// 全表示モード: only then is the list of hidden volumes read.
    private let showAll: () -> Bool
    /// Known to be hidden, in normal mode.
    private let isHidden: (String) -> Bool
    /// Called right before `broken` changes.
    private let willChange: () -> Void

    /// The pass under way.
    private(set) var running: Task<Void, Never>?
    /// Something changed since the running pass began.
    private var again = false

    init(api: BookqAPI, candidates: @escaping () -> [String], showAll: @escaping () -> Bool,
         isHidden: @escaping (String) -> Bool, willChange: @escaping () -> Void) {
        self.api = api
        self.candidates = candidates
        self.showAll = showAll
        self.isHidden = isHidden
        self.willChange = willChange
    }

    /// The broken volume that is `path` or holds it (an archive's folders
    /// are leaves of their own); nil when there is none.
    func volume(of path: String) -> String? {
        guard !broken.isEmpty else { return nil }
        if broken.contains(path) { return path }
        return ServerPath.ancestors(of: path).first { broken.contains($0) }
    }

    /// Asks once. A call during a pass is answered by one more pass.
    func start() {
        starts += 1
        // Pages have shown up: no need to ask about those.
        adopt(broken)
        guard running == nil else {
            again = true
            return
        }
        running = Task { [weak self] in
            repeat {
                self?.again = false
                await self?.ask()
            } while self?.again == true
            self?.running = nil
        }
    }

    private func adopt(_ found: ServerPathSet) {
        guard !(found.isEmpty && broken.isEmpty) else { return }
        let kept = ServerPathSet(candidates().filter(found.contains))
        guard kept != broken else { return }
        willChange()
        broken = kept
    }

    private func ask() async {
        let volumes = candidates()
        guard !volumes.isEmpty, let listing = try? await api.works() else { return }
        var pages: ServerPathMap<Int> = [:]
        for work in listing.works {
            for book in work.books { pages[book.path] = book.pages }
        }
        var readsHidden = true
        if showAll() {
            if let hidden = try? await api.works(hiddenOnly: true) {
                for work in hidden.works {
                    for book in work.books { pages[book.path] = book.pages }
                }
            } else {
                readsHidden = false
            }
        }
        var found = broken
        for volume in volumes {
            // Not asked about in normal mode, so what is known stays.
            if isHidden(volume) { continue }
            guard let count = pages[volume] else {
                // Not in a list — or in the one that could not be read.
                if readsHidden { found.remove(volume) }
                continue
            }
            guard count == 0 else {
                found.remove(volume)
                continue
            }
            // No answer to one: the next would not get any either.
            guard let status = try? await api.bookStatus(path: volume) else { break }
            if status == 404 {
                found.insert(volume)
            } else {
                found.remove(volume)
            }
        }
        adopt(found)
    }
}
