import BookqCore
import UIKit

/// Covers for the shelf: small, cached on disk, fetched as they scroll by.
@MainActor
final class Covers {
    private let directory: URL
    private let client: Client
    private let originals: Originals
    private let memory = NSCache<NSString, UIImage>()
    private var loading: [String: Task<UIImage?, Never>] = [:]

    init(directory: URL, client: Client, originals: Originals) {
        self.directory = directory
        self.client = client
        self.originals = originals
        memory.totalCostLimit = 96 * 1024 * 1024
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func name(_ file: LibraryPath, _ v: String, _ width: Int) -> String {
        Digest.of("\(file.raw)\0\(v)\0\(width)")
    }

    func ready(_ file: LibraryPath, version: String, width: Int = 400) -> UIImage? {
        memory.object(forKey: name(file, version, width) as NSString)
    }

    /// `width` is one of the server's: 200, 400 or 800.
    func image(_ file: LibraryPath, version: String, width: Int = 400) async -> UIImage? {
        let name = name(file, version, width)
        if let i = memory.object(forKey: name as NSString) { return i }
        if let t = loading[name] { return await t.value }
        let disk = directory.appending(path: name), client = client, originals = originals
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            func decode(_ d: Data) -> UIImage? { UIImage(data: d)?.preparingForDisplay() }
            if let d = try? Data(contentsOf: disk), let i = decode(d) { return i }
            for wait in [0.0, 1, 4] {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                await originals.quiet(.rest)
                guard let d = try? await client.thumb(file, width: width, version: version) else { continue }
                guard let i = decode(d) else { return nil }
                try? d.write(to: disk, options: .atomic)
                return i
            }
            return nil
        }
        loading[name] = task
        let image = await task.value
        loading[name] = nil
        if let image {
            memory.setObject(image, forKey: name as NSString,
                             cost: Int(image.size.width * image.size.height * image.scale * image.scale) * 4)
        }
        return image
    }
}
