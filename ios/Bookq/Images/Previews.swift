import BookqCore
import Foundation
import ImageIO
import UIKit

/// A small picture of every page of a volume, fetched in one go when the
/// volume is opened. A reader who turns pages faster than they arrive sees
/// these, never a blank screen.
@MainActor
final class Previews {
    private struct Pack {
        let data: Data
        let ranges: [Range<Int>]

        init?(_ data: Data) {
            func word(_ i: Int) -> Int {
                let b = data.startIndex + i * 4
                guard b + 4 <= data.endIndex else { return 0 }
                return Int(data[b]) | Int(data[b + 1]) << 8 | Int(data[b + 2]) << 16 | Int(data[b + 3]) << 24
            }
            let n = word(0)
            guard n > 0, 4 + n * 4 <= data.count else { return nil }
            var at = 4 + n * 4
            var ranges: [Range<Int>] = []
            for i in 0..<n {
                let next = at + word(i + 1)
                guard next <= data.count else { return nil }
                ranges.append(at..<next)
                at = next
            }
            self.data = data
            self.ranges = ranges
        }

        var hasGaps: Bool { ranges.contains(where: \.isEmpty) }

        subscript(page: Int) -> Data? {
            guard ranges.indices.contains(page), !ranges[page].isEmpty else { return nil }
            let r = ranges[page]
            return data.subdata(in: (data.startIndex + r.lowerBound)..<(data.startIndex + r.upperBound))
        }

        /// With the pictures of `new` that are missing here. nil when there are
        /// none: the server may know even less now.
        func filled(from new: Pack) -> Data? {
            guard new.ranges.count == ranges.count,
                  zip(ranges, new.ranges).contains(where: { $0.isEmpty && !$1.isEmpty }) else { return nil }
            let all = ranges.indices.map { self[$0] ?? new[$0] ?? Data() }
            let words = [all.count] + all.map(\.count)
            return Data(words.flatMap { n in [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: n >> $0) } }) + all.joined()
        }
    }

    /// The pictures of a volume arrived.
    let changed = Signal()
    private let directory: URL
    private let store: Store
    private let client: Client
    private let originals: Originals
    private let covers: Covers
    private var packs: [String: Pack] = [:]
    /// Whose pictures are at hand, the one asked for last at the end.
    private var recent: [String] = []
    /// The leaves around this one that are made ready, five back and eleven
    /// ahead, may each lie in another volume. The pictures are mapped files and
    /// cost next to nothing.
    private static let most = 20
    private struct Small: Hashable {
        let book: String
        let page: Int
        let tone: Tone
    }
    private var made: [Small: Picture] = [:]
    private var order: [Small] = []
    private var making: Task<Void, Never>?
    private var loading: [String: Task<Void, Never>] = [:]
    private var fetching: [LibraryPath: Task<Void, Never>] = [:]
    /// Those on the device in which pages are missing, once they were asked
    /// for anew. A page that is damaged will be missing again.
    private var renewed: Set<String> = []
    private let tidying: Task<Void, Never>
    private var closed = false

    init(directory: URL, store: Store, client: Client, originals: Originals, covers: Covers) {
        self.directory = directory
        self.store = store
        self.client = client
        self.originals = originals
        self.covers = covers
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tidying = Task.detached(priority: .utility) { Self.tidy(directory, store) }
        Task {
            await tidying.value
            originals.recount()
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forget() }
        }
    }

    private func forget() {
        making?.cancel()
        made = [:]
        order = []
    }

    func close() {
        closed = true
        for t in loading.values { t.cancel() }
        for t in fetching.values { t.cancel() }
        loading = [:]
        fetching = [:]
        // Nobody asks for anything any more.
        recent = []
        packs = [:]
        forget()
    }

    private func name(_ book: LoadedBook) -> String { book.stamp }

    /// Asked for again and again while the reader is near: whatever nobody asks
    /// for any more is what goes. `soon`: the reader is in this volume.
    func load(_ book: LoadedBook, soon: Bool = true) {
        guard !closed, !book.isGuess else { return }
        let name = name(book)
        recent.removeAll { $0 == name }
        recent.append(name)
        if recent.count > Self.most { packs[recent.removeFirst()] = nil }
        guard packs[name] == nil, loading[name] == nil else { return }
        let file = directory.appending(path: name), client = client, path = book.book.path
        loading[name] = Task {
            var data = await Task.detached { try? Data(contentsOf: file, options: .alwaysMapped) }.value
            let isOld = data != nil
            if !isOld { await originals.quiet(soon ? .soon : .rest) }
            var wait = 1.0
            while data == nil, recent.contains(name) {
                data = try? await client.previews(path)
                if let fresh = data {
                    data = await save(fresh, name, path) ?? fresh
                } else {
                    try? await Task.sleep(for: .seconds(wait))
                    wait = min(30, wait * 2)
                }
            }
            loading[name] = nil
            guard recent.contains(name), let data, let pack = Pack(data) else { return }
            packs[name] = pack
            changed.send()
            // The server may only not have been able to read them that time.
            guard isOld, pack.hasGaps, !renewed.contains(name) else { return }
            await originals.quiet(.rest)
            guard recent.contains(name), let fresh = try? await client.previews(path), recent.contains(name) else { return }
            renewed.insert(name)
            guard let all = Pack(fresh).flatMap({ pack.filled(from: $0) }), let new = Pack(await save(all, name, path) ?? all),
                  recent.contains(name) else { return }
            packs[name] = new
            changed.send()
        }
    }

    /// Only have them on disk, for a volume that is kept for later.
    func fetch(_ book: LoadedBook) {
        let name = name(book), client = client, path = book.book.path
        guard !closed, !FileManager.default.fileExists(atPath: directory.appending(path: name).path(percentEncoded: false)),
              fetching[path] == nil, originals.hasRoom(for: path) else { return }
        fetching[path] = Task(priority: .utility) {
            // Whoever cancels it has forgotten it already.
            defer { if !Task.isCancelled { fetching[path] = nil } }
            await originals.quiet(.kept)
            // The server may still be making them.
            for wait in [2.0, 5, 15, 45, 0] where !Task.isCancelled {
                if let data = try? await client.previews(path) {
                    if !Task.isCancelled { _ = await save(data, name, path) }
                    return
                }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// The reader does not want this volume here any longer.
    func drop(_ book: LibraryPath) { fetching.removeValue(forKey: book)?.cancel() }

    // MARK: Files

    /// From here on they count as part of the volume and leave with it. Those
    /// of an earlier state of the volume go at once; whoever still shows them
    /// has them mapped.
    private func save(_ data: Data, _ name: String, _ book: LibraryPath) async -> Data? {
        await tidying.value
        let directory = directory, store = store
        let kept = await Task.detached { () -> Data? in
            // Asked for before the volume changed, and slower than the new ones.
            if let now = Self.name(of: book, in: store), now != name { return nil }
            let file = directory.appending(path: name)
            guard (try? data.write(to: file, options: .atomic)) != nil else { return nil }
            if let old = store.addPreview(name, book: book, bytes: data.count) {
                try? FileManager.default.removeItem(at: directory.appending(path: old))
            }
            return try? Data(contentsOf: file, options: .alwaysMapped)
        }.value
        originals.recount()
        return kept
    }

    /// What the file of a volume is called, in the state it is known in now.
    private nonisolated static func name(of book: LibraryPath, in store: Store) -> String? {
        (store.book(book)?.book).map { LoadedBook($0, trims: false).stamp }
    }

    /// Once per start: every file here belongs to a volume of the library.
    nonisolated static func tidy(_ directory: URL, _ store: Store) {
        func remove(_ name: String) { try? FileManager.default.removeItem(at: directory.appending(path: name)) }
        // Files that came before anybody kept count, or right before the app
        // was stopped. Their names say what they show.
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var strange = Dictionary(files.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { a, _ in a })
        for n in store.previewNames() { strange[n] = nil }
        if !strange.isEmpty {
            for path in store.knownBooks() where !strange.isEmpty {
                guard let name = name(of: path, in: store), let file = strange.removeValue(forKey: name) else { continue }
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                store.addPreview(name, book: path, bytes: size).map(remove)
            }
            strange.keys.forEach(remove)
        }
        // A volume that has left the library keeps what goes with its pages.
        let alone = store.previewsAlone()
        guard !alone.isEmpty, let works = store.value("works", as: [Work].self), !works.isEmpty else { return }
        let closed = store.value("closedFiles", as: ClosedFiles.self)?.books ?? []
        let there = Set(works.flatMap { $0.books.map(\.path) } + closed)
        for path in alone where !there.contains(path) { store.dropPreview(of: path).map(remove) }
    }

    func jpeg(_ book: LoadedBook, _ page: Int) -> Data? {
        packs[name(book)]?[page]
    }

    /// The server could not make one of this page.
    func lacks(_ book: LoadedBook, _ page: Int) -> Bool {
        packs[name(book)].map { $0[page] == nil } ?? false
    }

    /// Unpack these before they are asked for, away from the reader's finger.
    func prepare(_ pages: [(book: LoadedBook, page: Int)], tone: Tone) {
        let missing = pages.compactMap { b, p -> (Small, Data)? in
            let k = Small(book: name(b), page: p, tone: tone)
            return made[k] == nil ? jpeg(b, p).map { (k, $0) } : nil
        }
        making?.cancel()
        guard !missing.isEmpty else { return }
        making = Task {
            for (k, j) in missing {
                let p = await Task.detached(priority: .userInitiated) { Renderer.small(j, tone: tone) }.value
                if let p { keep(p, k) }
                if Task.isCancelled { return }
            }
        }
    }

    private func keep(_ p: Picture, _ k: Small) {
        if made.updateValue(p, forKey: k) == nil { order.append(k) }
        // Those of long strips are several times larger than others.
        var pixels = made.values.reduce(0) { $0 + $1.width * $1.height }
        while order.count > 48 || (order.count > 1 && pixels > 16_000_000) {
            if let old = made.removeValue(forKey: order.removeFirst()) { pixels -= old.width * old.height }
        }
    }

    func image(_ book: LoadedBook, _ page: Int, tone: Tone) -> Picture? {
        let k = Small(book: name(book), page: page, tone: tone)
        if let p = made[k] { return p }
        if let j = jpeg(book, page) {
            guard let p = Renderer.small(j, tone: tone) else { return nil }
            keep(p, k)
            return p
        }
        // The cover was on the shelf a moment ago; of a long strip, only its top.
        guard page == 0, !book.book.pages[0].isStrip, let ref = book.refs.first ?? nil,
              let i = covers.ready(ref.file, version: ref.version)?.cgImage else { return nil }
        return Renderer.draw(i, crop: CGRect(x: 0, y: 0, width: 1, height: 1), width: i.width, height: i.height, tone: tone)
    }
}
