import BookqCore
import Foundation

/// The pages a pair speaks of. The server names the folder and the file; here
/// they are pages of a volume, with their size and version.
@MainActor
final class PairPages {
    enum Answer {
        case here(LoadedBook, Int)
        case coming
        /// Not a book that this device can open.
        case none
    }

    /// Something was found out.
    let changed = Signal()
    private let account: Account
    private var books: [LibraryPath: LoadedBook] = [:]
    /// Pages of the volume, by folder and by the name of the file.
    private var pages: [LibraryPath: [LibraryPath: Int]] = [:]
    /// Which volume a folder belongs to; nil for none.
    private var volumes: [LibraryPath: LibraryPath?] = [:]
    private var loading: [LibraryPath: Task<Void, Never>] = [:]
    private var lost: Set<LibraryPath> = []
    private var asking: Set<LibraryPath> = []
    private var asked: Set<LibraryPath> = []

    init(_ account: Account) {
        self.account = account
        account.library.changed.listen(self) { [weak self] in
            self?.volumes = [:]
            self?.lost = []
            self?.changed.send()
        }
        // The file tells its size when the server has not.
        account.originals.arrived.listen(self) { [weak self] ref in
            if self?.books[ref.book]?.book.lacksSizes == true { self?.changed.send() }
        }
    }

    func close() {
        for t in loading.values { t.cancel() }
    }

    func find(_ page: PairPageRef) -> Answer {
        guard let path = volume(of: page.folder) else { return ask(about: page.folder) }
        if let i = pages[page.folder]?[LibraryPath(page.name)], let b = books[path] { return .here(measured(b, i), i) }
        if books[path] == nil, !lost.contains(path) { load(path) }
        return loading[path] == nil ? .none : .coming
    }

    private func volume(of folder: LibraryPath) -> LibraryPath? {
        if let known = volumes[folder] { return known }
        let v = account.library.volume(with: folder)?.path
        volumes.updateValue(v, forKey: folder)
        return v
    }

    /// The list of works may be older than the book the other one has opened.
    private func ask(about folder: LibraryPath) -> Answer {
        let library = account.library
        if library.isConcealed(folder) { return .none }
        if !library.isLoaded || library.isStale || asking.contains(folder) { return .coming }
        guard asked.insert(folder).inserted else { return .none }
        asking.insert(folder)
        Task {
            await library.refresh()
            asking.remove(folder)
            changed.send()
        }
        return .coming
    }

    /// With the size of this page, if it can be known.
    private func measured(_ b: LoadedBook, _ i: Int) -> LoadedBook {
        guard b.book.pages[i].width == 0, let ref = b.refs[i], account.originals.has(ref),
              let size = Renderer.size(of: account.originals.url(ref)) else { return b }
        var book = b.book
        book.pages[i].width = Int(size.width)
        book.pages[i].height = Int(size.height)
        let new = LoadedBook(book, trims: Preferences.shared.trims)
        books[book.path] = new
        return new
    }

    private func load(_ path: LibraryPath) {
        guard loading[path] == nil else { return }
        let store = account.store, client = account.client, trims = Preferences.shared.trims
        loading[path] = Task {
            defer {
                loading[path] = nil
                changed.send()
            }
            var tag: String?
            if let kept = await Task.detached(operation: { store.book(path) }).value, !Task.isCancelled {
                tag = kept.etag
                take(LoadedBook(kept.book, trims: trims))
            }
            var isListed = false, pause = 1.0
            while !Task.isCancelled {
                do {
                    guard case .new(let b, let fresh) = try await client.book(path, etag: tag, wait: isListed ? 25000 : 0),
                          !b.pages.isEmpty, !Task.isCancelled else { return }
                    let all = await Task.detached { LoadedBook(store.take(b, etag: fresh), trims: trims) }.value
                    guard !Task.isCancelled else { return }
                    let isOther = books[path]?.stamp != all.stamp
                    take(all)
                    if isOther { await account.originals.tidy(path) }
                    if b.complete { return }
                    tag = fresh
                    isListed = true
                } catch Client.Failure.status(404) {
                    lost.insert(path)
                    return
                } catch {
                    // What it has not told by now, the files will.
                    if books[path] != nil { return }
                    try? await Task.sleep(for: .seconds(pause))
                    pause = min(30, pause * 2)
                }
            }
        }
    }

    private func take(_ b: LoadedBook) {
        books[b.book.path] = b
        var start = 0
        for p in b.book.parts {
            let end = min(start + p.pages, b.count)
            pages[p.path] = Dictionary((start..<max(start, end)).map { (LibraryPath(b.book.pages[$0].name), $0) },
                                       uniquingKeysWith: { a, _ in a })
            start = max(start, end)
        }
        account.previews.load(b)
        changed.send()
    }
}

extension Library {
    /// The volume that has this folder in it, as one of its parts or whole.
    func volume(with folder: LibraryPath) -> BookSummary? {
        work(with: folder)?.books.first { $0.path == folder }
            ?? works.lazy.flatMap(\.books).first { $0.parts.contains { $0.path == folder } }
    }

    /// What a pair must not show here, nor send.
    func isBarred(_ folder: LibraryPath) -> Bool { volume(with: folder) == nil && isConcealed(folder) }
}

extension Account {
    /// How a pair calls this page. Nothing if the server cannot say now.
    func reference(to spot: Spot) async -> PairPageRef? {
        let store = store, path = spot.book
        let kept = await Task.detached { store.book(path) }.value
        var book = kept?.book
        // The files may have other names by now. Who shows the book looks
        // after what is stored, and nobody waits long when there is a list.
        if case .new(let b, _) = try? await client.book(path, etag: kept?.etag, wait: 0, limit: kept == nil ? nil : 3),
           !b.pages.isEmpty { book = b }
        guard let book, !book.pages.isEmpty else { return nil }
        let page = min(max(spot.page, 0), book.pages.count - 1)
        return book.locate(page).map { PairPageRef(folder: $0.part.path, name: book.pages[page].name) }
    }
}
