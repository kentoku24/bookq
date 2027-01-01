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
        let place: CGRect?
        let shape: CGFloat?
        /// The page's frame has changed since, and shows another part of it
        /// or in another shape.
        var isOutdated = false

        func isMade(from picture: CurlPicture) -> Bool {
            image === picture.image && place == picture.place && shape == picture.shape
        }
    }

    private let queue: any MTLCommandQueue
    private let worker = DispatchQueue(label: "page curl textures", qos: .userInitiated)
    private var entries: [Int: Entry] = [:]
    /// Pages being made, and from which bitmap.
    private var pending: [Int: CurlPicture] = [:]
    /// A texture has arrived for this page.
    var onReady: ((_ page: Int) -> Void)?

    init(queue: any MTLCommandQueue) {
        self.queue = queue
    }

    /// The page's texture, perhaps of an older bitmap of it.
    func texture(ofPage page: Int) -> (any MTLTexture)? {
        entries[page]?.texture
    }

    /// A frame about to show the page has to wait for its texture.
    func isMissing(_ page: Int) -> Bool {
        entries[page]?.isOutdated ?? true
    }

    /// The page's frame has changed; `picture` is what it shows now.
    func frameChanged(page: Int, picture: CurlPicture) {
        guard let entry = entries[page] else { return }
        entries[page]?.isOutdated = !entry.isMade(from: picture)
    }

    /// Nothing is to be seen of the page any more.
    func drop(_ page: Int) {
        entries[page] = nil
        pending[page] = nil
    }

    /// Have a texture of `picture` for `page` soon.
    func prepare(page: Int, picture: CurlPicture) {
        guard entries[page]?.isMade(from: picture) != true, !picture.isSame(as: pending[page])
        else { return }
        pending[page] = picture
        let queue = queue
        worker.async { [weak self] in
            let made = Made(texture: Self.make(from: picture, queue: queue, verified: true))
            Task { @MainActor in
                // Another bitmap of the page may have come, or the page may
                // no longer be wanted.
                guard let self, picture.isSame(as: self.pending[page]) else { return }
                self.pending[page] = nil
                guard let texture = made.texture else { return }
                self.entries[page] = Entry(texture: texture, image: picture.image,
                                           place: picture.place, shape: picture.shape)
                self.onReady?(page)
            }
        }
    }

    /// A finished texture on its way to the main actor: the worker is done
    /// with it.
    private struct Made: @unchecked Sendable {
        let texture: (any MTLTexture)?
    }

    /// Have it now: a frame is about to show the page and has nothing of it,
    /// or nothing that fits.
    func prepareNow(page: Int, picture: CurlPicture) {
        guard isMissing(page), let texture = Self.make(from: picture, queue: queue)
        else { return }
        pending[page] = nil
        entries[page] = Entry(texture: texture, image: picture.image, place: picture.place,
                              shape: picture.shape)
    }

    /// Let go of every page but these.
    func keep(only pages: Set<Int>) {
        for page in entries.keys where !pages.contains(page) { entries[page] = nil }
        for page in pending.keys where !pages.contains(page) { pending[page] = nil }
    }

    private nonisolated static func make(from picture: CurlPicture, queue: any MTLCommandQueue,
                                         verified: Bool = false) -> (any MTLTexture)? {
        guard let bitmap = picture.image.cgImage else { return nil }
        return CurlTexture.make(from: bitmap, place: picture.place, shape: picture.shape,
                                queue: queue, verified: verified)
    }
}
