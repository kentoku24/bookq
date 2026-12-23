import BookqCore
import UIKit

/// Pages drawn for the screen, ahead of being shown.
///
/// Like `Originals`: the pager says which pictures it wants, nearest first.
/// Those are drawn and held; the rest are let go.
@MainActor
final class Pictures {
    struct Key: Hashable, Sendable {
        let ref: PageRef
        let crop: CGRect
        let width: Int
        let height: Int
        let tone: Tone
    }

    var onReady: ((Key) -> Void)?
    private let originals: Originals
    private var held: [Key: Picture] = [:]
    private var wants: [Key] = []
    private var running: Set<Key> = []
    private let queue = DispatchQueue(label: "pages", qos: .userInitiated, attributes: .concurrent)
    private let atOnce = 2

    init(originals: Originals) {
        self.originals = originals
        originals.arrived.listen(self) { [weak self] _ in self?.pump() }
    }

    subscript(key: Key) -> Picture? { held[key] }

    /// There is no picture in this page, and there will be none.
    func isLost(_ ref: PageRef) -> Bool { originals.isUnreadable(ref) }

    func want(_ keys: [Key]) {
        wants = keys
        let keep = Set(keys)
        for k in held.keys where !keep.contains(k) { held[k] = nil }
        pump()
    }

    private func pump() {
        for k in wants {
            guard running.count < atOnce else { return }
            guard held[k] == nil, !running.contains(k), originals.has(k.ref), !isLost(k.ref) else { continue }
            running.insert(k)
            let file = originals.url(k.ref)
            queue.async { [weak self] in
                let image = Renderer.page(file, crop: k.crop, width: k.width, height: k.height, tone: k.tone, more: true)
                Task { @MainActor in self?.finished(k, image) }
            }
        }
    }

    private func finished(_ k: Key, _ image: Picture?) {
        running.remove(k)
        if let image {
            if wants.contains(k) {
                held[k] = image
                onReady?(k)
            }
        } else if originals.isBroken(k.ref) {
            onReady?(k)
        }
        pump()
    }
}
