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
        let isCover = p.spot.page == 0
        let height = Int((CGFloat(width) / aspect).rounded())
        let ref = PageRef(book: p.spot.book, file: file, version: page.version)
        var made: Picture?
        if account.originals.has(ref) {
            let url = account.originals.url(ref)
            made = await Task.detached(priority: .userInitiated) {
                let small = isCover ? nil : Renderer.page(url, crop: Self.whole, width: 120, height: Int(120 / page.aspect), tone: .white)
                let crop = Self.crop(page, aspect: aspect, cover: isCover, small)
                return Renderer.page(url, crop: crop, width: width, height: height, tone: tone)
            }.value
        }
        if made == nil, let cover = await account.covers.image(file, version: page.version, width: 800)?.cgImage {
            made = await Task.detached(priority: .userInitiated) {
                let small = isCover ? nil : Renderer.draw(cover, crop: Self.whole, width: 120, height: Int(120 / page.aspect), tone: .white)
                let crop = Self.crop(page, aspect: aspect, cover: isCover, small)
                return Renderer.draw(cover, crop: crop, width: width, height: height, tone: tone)
            }.value
        }
        if let made { memory.setObject(made, forKey: key) }
        return made
    }

    private nonisolated static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// A tier of panels, as wide as the page: the first one, unless another
    /// has clearly more in it. An empty sky reminds nobody of anything.
    nonisolated static func crop(_ page: Page, aspect: CGFloat, cover: Bool, _ small: Picture?) -> CGRect {
        let m = page.trim
        let width = 1 - m.left - m.right
        let height = min(width * page.aspect / aspect, 1)
        if cover { return CGRect(x: m.left, y: (1 - height) * 0.28, width: width, height: height) }
        var edges = [m.top]
        for c in page.cuts where c - edges.last! > 0.12 { edges.append(c) }
        if 1 - m.bottom - edges.last! > 0.12 { edges.append(1 - m.bottom) }
        if edges.count < 3 { edges = [m.top, m.top + height, m.top + height * 2].filter { $0 <= 1 } + [1] }
        let tops = zip(edges, edges.dropFirst()).map { a, b in
            // Centre the tier; a tall one is cut at its foot.
            min(max(b - a > height ? a : (a + b - height) / 2, 0), 1 - height)
        }
        var y = tops.first ?? 0
        if let small {
            let rows = small.liveliness()
            func life(_ y: CGFloat) -> Double {
                let from = min(Int(y * CGFloat(rows.count)), rows.count - 1)
                let to = min(max(Int((y + height) * CGFloat(rows.count)), from + 1), rows.count)
                return rows[from..<to].reduce(0, +) / Double(to - from)
            }
            if let best = tops.max(by: { life($0) < life($1) }), life(best) > life(y) * 1.35 { y = best }
        }
        return CGRect(x: m.left, y: y, width: width, height: height)
    }
}
