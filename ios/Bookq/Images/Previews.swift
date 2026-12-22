import BookqCore
import Foundation
import ImageIO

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
    }

    /// The pictures of a volume arrived.
    let changed = Signal()
    private let directory: URL
    private let client: Client
    private var packs: [String: Pack] = [:]
    private var recent: [String] = []
    private var loading: Set<String> = []

    init(directory: URL, client: Client) {
        self.directory = directory
        self.client = client
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func name(_ book: LoadedBook) -> String { book.stamp }

    func load(_ book: LoadedBook) {
        let name = name(book)
        recent.removeAll { $0 == name }
        recent.append(name)
        if recent.count > 4 { packs[recent.removeFirst()] = nil }
        guard packs[name] == nil, !loading.contains(name), !book.isGuess else { return }
        loading.insert(name)
        let file = directory.appending(path: name), client = client, path = book.book.path
        Task {
            var data = await Task.detached { try? Data(contentsOf: file, options: .alwaysMapped) }.value
            for wait in [0.0, 1, 3, 8] where data == nil {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                data = try? await client.previews(path)
                if let data { await Task.detached { try? data.write(to: file, options: .atomic) }.value }
            }
            loading.remove(name)
            guard let data, let pack = Pack(data) else { return }
            packs[name] = pack
            changed.send()
        }
    }

    /// Only have them on disk, for a volume that is kept for later.
    func fetch(_ book: LoadedBook) {
        let file = directory.appending(path: name(book)), client = client, path = book.book.path
        guard !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return }
        Task.detached(priority: .utility) { try? await client.previews(path).write(to: file, options: .atomic) }
    }

    func jpeg(_ book: LoadedBook, _ page: Int) -> Data? {
        guard let p = packs[name(book)], p.ranges.indices.contains(page), !p.ranges[page].isEmpty else { return nil }
        let r = p.ranges[page]
        return p.data.subdata(in: (p.data.startIndex + r.lowerBound)..<(p.data.startIndex + r.upperBound))
    }

    func image(_ book: LoadedBook, _ page: Int, tone: Tone) -> Picture? {
        jpeg(book, page).flatMap { Renderer.small($0, tone: tone) }
    }
}
