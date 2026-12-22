import BookqCore
import UIKit

/// The panel a reader stopped at, for the top of the shelf. People remember
/// pictures, not page numbers.
@MainActor
final class Scenes {
    private let account: Account
    private let memory = NSCache<NSString, Picture>()
    private var running: Set<String> = []

    init(account: Account) {
        self.account = account
        memory.countLimit = 24
    }

    /// `aspect` is width over height of the strip to fill.
    func image(_ p: Ongoing, width: Int, aspect: CGFloat, tone: Tone) async -> Picture? {
        let key = "\(p.spot.book.raw)\0\(p.spot.page)\0\(width)\0\(aspect)\0\(tone.level)" as NSString
        if let i = memory.object(forKey: key) { return i }
        var book = account.store.book(p.spot.book)?.book
        if book == nil, case .new(let b, let tag) = try? await account.client.book(p.spot.book, etag: nil, wait: 0) {
            account.store.keep(b, etag: tag)
            book = b
        }
        let page: Page, file: LibraryPath
        if let book, let f = book.file(p.spot.page) {
            page = book.pages[p.spot.page]
            file = f
        } else {
            page = Page(name: "", version: p.book.v)
            file = p.book.cover
        }
        let crop = Self.crop(page, aspect: aspect, cover: p.spot.page == 0)
        let height = Int((CGFloat(width) / aspect).rounded())
        let ref = PageRef(book: p.spot.book, file: file, version: page.version)
        var made: Picture?
        if account.originals.has(ref) {
            let url = account.originals.url(ref)
            made = await Task.detached(priority: .userInitiated) {
                Renderer.page(url, crop: crop, width: width, height: height, tone: tone)
            }.value
        }
        if made == nil, let cover = await account.covers.image(file, version: page.version, width: 800)?.cgImage {
            made = await Task.detached(priority: .userInitiated) {
                Renderer.draw(cover, crop: crop, width: width, height: height, tone: tone)
            }.value
        }
        if let made { memory.setObject(made, forKey: key) }
        return made
    }

    /// The first tier of panels, as wide as the page.
    static func crop(_ page: Page, aspect: CGFloat, cover: Bool) -> CGRect {
        let m = page.trim
        let width = 1 - m.left - m.right
        let height = min(width * page.aspect / aspect, 1)
        if cover { return CGRect(x: m.left, y: (1 - height) * 0.28, width: width, height: height) }
        let top = m.top
        let tier = page.cuts.first { $0 - top > 0.12 } ?? (top + height)
        // Centre the tier; a tall one is cut at its foot.
        let y = tier - top > height ? top : (top + tier - height) / 2
        return CGRect(x: m.left, y: min(max(y, 0), 1 - height), width: width, height: height)
    }
}
