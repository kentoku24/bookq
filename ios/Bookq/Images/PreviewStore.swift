import BookqCore
import Combine
import Foundation
import UIKit

/// Small pictures of every page of a volume (`/api/v1/book-previews`): what
/// a page shows until its own image is there.
///
/// Nothing waits for them, and they never use the image pipeline's slots.
/// `open(_:)` … `close(_:)` brackets a reader's use of a leaf; the volume it
/// lies in comes from `BookFactsStore`, which the reader opens beside this.
/// Each open volume is asked about once: the copy kept on the device is used
/// at once, then checked with the server. `prepare(_:)` decodes off the main
/// thread, and `image(ofLeaf:name:)` returns what is ready.
///
/// The packs are files of the image cache, named by their request: per
/// server and account, counted in its size, cleared with it, and trimmed by
/// the same rule.
@MainActor
final class PreviewStore {
    /// More pictures are ready, or they belong to other pages than before.
    let changes = PassthroughSubject<Void, Never>()

    nonisolated static let firstRetry: TimeInterval = 1
    nonisolated static let longestRetry: TimeInterval = 30
    /// Decoded pictures held at once (about 0.3 MB each) …
    nonisolated static let maxDecoded = 48
    /// … and their pixels: a strip's picture has up to a million.
    nonisolated static let maxDecodedPixels: CGFloat = 16_000_000
    /// Decoded together, so that the page list redraws a few times rather
    /// than once per page.
    private static let batch = 6

    /// A page of a chapter.
    struct Page: Sendable {
        var leaf: String
        var name: String
    }

    private let apiProvider: () -> BookqAPI?
    private let scopeProvider: () -> String
    private let facts: BookFactsStore
    private let pipeline: ImagePipeline
    /// Injectable for tests; must throw when its task is cancelled.
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var factsWatch: AnyCancellable?

    /// A leaf some reader has open, and its volume once known.
    private struct Open {
        var count = 0
        var book: String?
    }
    private var opened: ServerPathMap<Open> = [:]
    /// Volumes being asked about. An entry stays after its task ended, so
    /// that a volume is asked about once per opening.
    private var asking: ServerPathMap<Task<Void, Never>> = [:]

    /// The packs of open volumes. `id` tells a replaced pack's pictures
    /// from the new one's.
    private struct Loaded {
        var id: Int
        var pack: PreviewPack
    }
    private var packs: ServerPathMap<Loaded> = [:]
    private var lastPackID = 0

    private struct Key: Hashable {
        var pack: Int
        var page: Int
    }
    private struct Picture {
        var page: Page
        var image: UIImage
    }
    private var decoded: [Key: Picture] = [:]
    /// Keys of `decoded`, the one used last at the end.
    private var recent: [Key] = []
    /// Pages to decode, first come first; those whose pack is not here yet
    /// wait for it.
    private var wanted: [Page] = []
    private var decoding = false

    /// Tasks of a scope the app has left must not write into the new one.
    private var epoch = 0
    private var scope: String

    init(apiProvider: @escaping () -> BookqAPI?, scopeProvider: @escaping () -> String,
         facts: BookFactsStore, pipeline: ImagePipeline = .shared,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
             try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
         }) {
        self.apiProvider = apiProvider
        self.scopeProvider = scopeProvider
        self.facts = facts
        self.pipeline = pipeline
        self.sleep = sleep
        scope = scopeProvider()
        factsWatch = facts.changes.sink { [weak self] book in self?.factsChanged(book) }
    }

    // MARK: - Pictures

    /// The picture of a page, if it is decoded. Never waits.
    func image(ofLeaf leaf: String, name: String) -> UIImage? {
        followScope()
        guard let (loaded, index) = place(of: Page(leaf: leaf, name: name)) else { return nil }
        return use(Key(pack: loaded.id, page: index))
    }

    /// Decodes these pages next, in this order. Pages whose pack is still on
    /// its way are decoded when it arrives.
    func prepare(_ pages: [Page]) {
        followScope()
        wanted.removeAll { old in
            pages.contains {
                ServerPath.same($0.name, old.name) && ServerPath.same($0.leaf, old.leaf)
            }
        }
        wanted = Array((pages + wanted).prefix(Self.maxDecoded))
        decodeWanted()
    }

    /// Which picture of which pack a page is.
    private func place(of page: Page) -> (Loaded, Int)? {
        guard let book = facts.bookPath(ofLeaf: page.leaf), let loaded = packs[book],
              let known = facts.facts(for: page.leaf)?.book,
              let index = loaded.pack.index(ofLeaf: page.leaf, name: page.name, in: known)
        else { return nil }
        return (loaded, index)
    }

    private func use(_ key: Key) -> UIImage? {
        guard let image = decoded[key]?.image else { return nil }
        if recent.last != key, let i = recent.firstIndex(of: key) {
            recent.append(recent.remove(at: i))
        }
        return image
    }

    private func decodeWanted() {
        guard !decoding else { return }
        var next: [(key: Key, page: Page, jpeg: Data)] = []
        wanted.removeAll { page in
            guard next.count < Self.batch, let (loaded, index) = place(of: page) else { return false }
            let key = Key(pack: loaded.id, page: index)
            if use(key) == nil, let jpeg = loaded.pack[index] { next.append((key, page, jpeg)) }
            return true
        }
        guard !next.isEmpty else { return }
        decoding = true
        let work = next
        Task { [weak self] in
            let images = await Task.detached(priority: .userInitiated) {
                work.map {
                    ($0.key, $0.page,
                     try? ImageDecoder.decode($0.jpeg, target: .original, onSourceSize: { _ in }))
                }
            }.value
            self?.decodingEnded(images)
        }
    }

    private func decodingEnded(_ images: [(Key, Page, DecodedImage?)]) {
        decoding = false
        let live = Set(packs.values.map(\.id))
        var any = false
        for case (let key, let page, let image?) in images where live.contains(key.pack) {
            decoded[key] = Picture(page: page, image: image.image)
            recent.append(key)
            any = true
        }
        var pixels = recent.reduce(0) { $0 + pixelCount(of: $1) }
        while recent.count > Self.maxDecoded
                || (recent.count > 1 && pixels > Self.maxDecodedPixels) {
            let oldest = recent.removeFirst()
            pixels -= pixelCount(of: oldest)
            decoded[oldest] = nil
        }
        if any { changes.send() }
        decodeWanted()
    }

    private func pixelCount(of key: Key) -> CGFloat {
        decoded[key].map { $0.image.size.width * $0.image.size.height } ?? 0
    }

    // MARK: - Open volumes

    /// A reader opened `leaf`: its volume is asked about as soon as the
    /// volume is known, once until the last `close`.
    func open(_ leaf: String) {
        followScope()
        var entry = opened[leaf] ?? Open()
        entry.count += 1
        opened[leaf] = entry
        find(leaf)
    }

    /// Balances one `open`. With the last of a volume's leaves its requests,
    /// waits and pictures end; opening one of them later asks again.
    func close(_ leaf: String) {
        guard var entry = opened[leaf] else { return }
        entry.count -= 1
        guard entry.count <= 0 else {
            opened[leaf] = entry
            return
        }
        opened.removeValue(forKey: leaf)
        wanted.removeAll { ServerPath.same($0.leaf, leaf) }
        if let book = entry.book { leave(book) }
    }

    private func find(_ leaf: String) {
        guard let entry = opened[leaf], let book = facts.bookPath(ofLeaf: leaf) else { return }
        if let old = entry.book, ServerPath.same(old, book) { return }
        opened[leaf]?.book = book
        if let old = entry.book { leave(old) }
        ask(book)
    }

    /// Ends what is going on for `book` once no open leaf lies in it.
    private func leave(_ book: String) {
        guard !opened.contains(where: { $0.value.book.map { ServerPath.same($0, book) } ?? false })
        else { return }
        asking.removeValue(forKey: book)?.cancel()
        if let old = packs.removeValue(forKey: book) { forget(pack: old.id) }
    }

    private func factsChanged(_ book: String) {
        followScope()
        for leaf in opened.keys { find(leaf) }
        // The same pack may fit the volume now, or no longer.
        if packs[book] != nil {
            decodeWanted()
            changes.send()
        }
    }

    // MARK: - Asking

    private func ask(_ book: String) {
        guard asking[book] == nil else { return }
        let epoch = epoch, scope = scope
        let pipeline = pipeline
        asking[book] = Task { [weak self] in
            let disk = ImageDiskCache(root: pipeline.diskRoot, scope: scope)
            var etag: String?
            var triedKept = false
            var retry = Self.firstRetry
            while !Task.isCancelled {
                guard let self, self.isCurrent(epoch) else { return }
                guard let api = self.apiProvider() else {
                    guard await self.pauses(retry) else { return }
                    retry = min(retry * 2, Self.longestRetry)
                    continue
                }
                let url = api.bookPreviewsURL(path: book)
                if !triedKept {
                    triedKept = true
                    if let kept = await Self.read(url, from: disk) {
                        guard self.isCurrent(epoch) else { return }
                        etag = kept.etag
                        self.adopt(kept.pack, for: book)
                    }
                }
                // Taken before the bytes are: an answer that crosses a cache
                // clear is not kept.
                let generation = pipeline.diskGeneration.current
                do {
                    let answer = try await api.bookPreviews(path: book, etag: etag)
                    guard self.isCurrent(epoch) else { return }
                    switch answer {
                    case .making(let after):
                        retry = Self.firstRetry
                        guard await self.pauses(after) else { return }
                    case .notModified:
                        return
                    case .pack(let body, let etag):
                        // A broken one says nothing about the kept copy.
                        guard let pack = await Self.keep(body, etag: etag, as: url, in: disk,
                                                         generation: generation,
                                                         gate: pipeline.diskGeneration),
                              self.isCurrent(epoch) else { return }
                        self.adopt(pack, for: book)
                        await pipeline.noteDiskWrite()
                        return
                    }
                } catch {
                    guard self.isCurrent(epoch), !Self.isRefusal(error),
                          await self.pauses(retry) else { return }
                    retry = min(retry * 2, Self.longestRetry)
                }
            }
        }
    }

    /// The server's word about this volume (not there, not for this
    /// account), as opposed to being busy or out of reach.
    private nonisolated static func isRefusal(_ error: any Error) -> Bool {
        switch error {
        case APIError.status(let status), APIError.unauthorized(let status):
            return (400..<500).contains(status) && status != 429
        default:
            return false
        }
    }

    /// False when the task was cancelled meanwhile.
    private func pauses(_ seconds: TimeInterval) async -> Bool {
        do { try await sleep(seconds) } catch { return false }
        return !Task.isCancelled
    }

    private func adopt(_ pack: PreviewPack, for book: String) {
        // What was ready stays ready, from the new pack.
        var again: [Page] = []
        if let old = packs[book] {
            again = recent.reversed().filter { $0.pack == old.id }.compactMap { decoded[$0]?.page }
            forget(pack: old.id)
        }
        lastPackID += 1
        packs[book] = Loaded(id: lastPackID, pack: pack)
        prepare(again)
    }

    private func forget(pack id: Int) {
        decoded = decoded.filter { $0.key.pack != id }
        recent.removeAll { $0.pack == id }
    }

    // MARK: - Scope

    /// Server or account switched: nothing of the old scope is shown or
    /// asked about any more. Open leaves are looked up again as
    /// `BookFactsStore` learns their volumes in the new one.
    private func followScope() {
        let now = scopeProvider()
        guard now != scope else { return }
        scope = now
        epoch += 1
        for (_, task) in asking { task.cancel() }
        asking = [:]
        packs = [:]
        decoded = [:]
        recent = []
        for leaf in opened.keys {
            opened[leaf]?.book = nil
            find(leaf)
        }
    }

    /// Whether a task that began in `epoch` may still act.
    private func isCurrent(_ epoch: Int) -> Bool {
        followScope()
        return self.epoch == epoch && !Task.isCancelled
    }

    // MARK: - The copies on the device

    /// Bytes the kept pack of a volume takes on the device; 0 without one.
    /// `book` is the volume's own path (`BookFacts.path`), not a chapter's.
    func bytes(of book: String) -> Int64 {
        guard let url = apiProvider()?.bookPreviewsURL(path: book) else { return 0 }
        let file = ImageDiskCache(root: pipeline.diskRoot, scope: scopeProvider()).fileURL(for: url)
        let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
        return size?.int64Value ?? 0
    }

    /// Drops the kept pack of a volume whose last downloaded chapter the
    /// user deletes from `offline`. A volume read without being downloaded
    /// is not touched: its pack ages out of the image cache like a page.
    func follow(_ offline: OfflineStore) {
        offline.onDeleted = { [weak self, weak offline] leaves in
            guard let self, let offline else { return }
            for leaf in leaves {
                guard let book = self.facts.bookPath(ofLeaf: leaf), self.bytes(of: book) > 0,
                      let known = self.facts.facts(for: leaf)?.book else { continue }
                let chapters = known.parts.isEmpty ? [known.path] : known.parts.map(\.path)
                if chapters.allSatisfy({ offline.records[$0] == nil }) { self.discard(book) }
            }
        }
    }

    private func discard(_ book: String) {
        guard let url = apiProvider()?.bookPreviewsURL(path: book) else { return }
        let disk = ImageDiskCache(root: pipeline.diskRoot, scope: scopeProvider())
        let gate = pipeline.diskGeneration
        Task.detached(priority: .utility) {
            disk.remove(url, generation: gate.current, gate: gate)
        }
    }

    private nonisolated static func read(
        _ url: URL, from disk: ImageDiskCache
    ) async -> (pack: PreviewPack, etag: String?)? {
        await Task.detached(priority: .userInitiated) {
            guard let entry = disk.read(url), let pack = PreviewPack(entry.data) else { return nil }
            return (pack, entry.etag)
        }.value
    }

    /// Checks and stores a fetched pack; nil when it is not a whole one.
    /// The stored one is returned mapped, so an open volume costs no memory
    /// for the pages nobody looks at.
    private nonisolated static func keep(
        _ body: Data, etag: String?, as url: URL, in disk: ImageDiskCache,
        generation: UInt64, gate: ImageDiskGeneration
    ) async -> PreviewPack? {
        await Task.detached(priority: .utility) {
            guard let pack = PreviewPack(body) else { return nil }
            guard disk.write(body, etag: etag, validatedAt: Date(), for: url,
                             generation: generation, gate: gate),
                  let stored = disk.read(url) else { return pack }
            return PreviewPack(stored.data) ?? pack
        }.value
    }
}
