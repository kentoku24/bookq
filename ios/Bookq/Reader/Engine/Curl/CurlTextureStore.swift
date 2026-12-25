import Metal
import UIKit

/// The pages near the reader as textures, made before a turn needs them.
@MainActor
final class CurlTextureStore {
    private struct Entry {
        let texture: any MTLTexture
        /// The bitmap it was made from. Weak: a texture must not keep a
        /// bitmap alive that the image cache has let go of.
        weak var image: UIImage?
    }

    private let queue: any MTLCommandQueue
    private let worker = DispatchQueue(label: "page curl textures", qos: .userInitiated)
    private var entries: [Int: Entry] = [:]
    /// Pages being made, and from which bitmap.
    private var pending: [Int: UIImage] = [:]
    /// A texture has arrived for this page.
    var onReady: ((_ page: Int) -> Void)?

    init(queue: any MTLCommandQueue) {
        self.queue = queue
    }

    /// The page's texture, perhaps of an older bitmap of it.
    func texture(ofPage page: Int) -> (any MTLTexture)? {
        entries[page]?.texture
    }

    /// Have a texture of `image` for `page` soon.
    func prepare(page: Int, image: UIImage) {
        guard entries[page]?.image !== image, pending[page] !== image else { return }
        pending[page] = image
        let queue = queue
        worker.async { [weak self] in
            let made = Made(texture: Self.make(from: image, queue: queue, verified: true))
            Task { @MainActor in
                // Another bitmap of the page may have come, or the page may
                // no longer be wanted.
                guard let self, self.pending[page] === image else { return }
                self.pending[page] = nil
                guard let texture = made.texture else { return }
                self.entries[page] = Entry(texture: texture, image: image)
                self.onReady?(page)
            }
        }
    }

    /// A finished texture on its way to the main actor: the worker is done
    /// with it.
    private struct Made: @unchecked Sendable {
        let texture: (any MTLTexture)?
    }

    /// Have it now: a frame is about to show the page and has nothing of it.
    func prepareNow(page: Int, image: UIImage) {
        guard entries[page] == nil, let texture = Self.make(from: image, queue: queue)
        else { return }
        pending[page] = nil
        entries[page] = Entry(texture: texture, image: image)
    }

    /// Let go of every page but these.
    func keep(only pages: Set<Int>) {
        for page in entries.keys where !pages.contains(page) { entries[page] = nil }
        for page in pending.keys where !pages.contains(page) { pending[page] = nil }
    }

    private nonisolated static func make(from image: UIImage, queue: any MTLCommandQueue,
                                         verified: Bool = false) -> (any MTLTexture)? {
        guard let bitmap = image.cgImage else { return nil }
        return CurlTexture.make(from: bitmap, queue: queue, verified: verified)
    }
}
