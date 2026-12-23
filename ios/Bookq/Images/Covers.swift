import BookqCore
import ImageIO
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

    /// The cover of a volume; out of reach of the server, made from its first
    /// page if that is on the device.
    func image(of b: BookSummary, width: Int = 400) async -> UIImage? {
        guard !b.cover.raw.isEmpty else { return nil }
        let ref = PageRef(book: b.path, file: b.cover, version: b.v)
        return await image(b.cover, version: b.v, width: width, original: originals.has(ref) ? originals.url(ref) : nil)
    }

    /// `width` is one of the server's: 200, 400 or 800.
    func image(_ file: LibraryPath, version: String, width: Int = 400, original: URL? = nil) async -> UIImage? {
        let name = name(file, version, width)
        if let i = memory.object(forKey: name as NSString) { return i }
        if let t = loading[name] { return await t.value }
        let disk = directory.appending(path: name), client = client, originals = originals
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            func decode(_ d: Data) -> UIImage? { UIImage(data: d).map(Self.top)?.preparingForDisplay() }
            if let d = try? Data(contentsOf: disk), let i = decode(d) { return i }
            if let original, let i = Self.shrink(original, to: width) { return i }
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

    /// Of a long strip, as much as a cover shows.
    private nonisolated static func top(_ i: UIImage) -> UIImage {
        guard let c = i.cgImage, Double(c.width) <= Double(c.height) * 0.4 else { return i }
        return c.cropping(to: CGRect(x: 0, y: 0, width: c.width, height: Int(Double(c.width) * 1.42))).map { UIImage(cgImage: $0) } ?? i
    }

    private nonisolated static func shrink(_ url: URL, to width: Int) -> UIImage? {
        if let s = Renderer.size(of: url), s.width <= s.height * 0.4 { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: width * 3 / 2] as CFDictionary
        return CGImageSourceCreateWithURL(url as CFURL, nil)
            .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options) }.map { UIImage(cgImage: $0) }
    }
}
