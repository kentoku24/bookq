import BookqCore
import Foundation

/// A volume with everything the reader works out about it once.
struct LoadedBook: Sendable {
    let book: Book
    /// Known only from the shelf: page count and cover, no names or sizes.
    let isGuess: Bool
    let refs: [PageRef?]
    let cropping: Cropping
    /// Changes with any page of the volume.
    let stamp: String
    private(set) var faces: [Face] = []
    private var faceOf: [Int] = []

    init(_ book: Book, trims: Bool) {
        self.book = book
        isGuess = false
        var refs: [PageRef?] = []
        refs.reserveCapacity(book.pages.count)
        var start = 0
        for part in book.parts {
            for i in start..<min(start + part.pages, book.pages.count) {
                refs.append(PageRef(book: book.path, file: part.path.child(book.pages[i].name),
                                    version: book.pages[i].version))
            }
            start += part.pages
        }
        while refs.count < book.pages.count { refs.append(nil) }
        self.refs = refs
        cropping = trims ? Cropping(pages: book.pages) : .off
        stamp = Digest.of(refs.map { $0?.name ?? "-" }.joined())
        group(paired: false, pins: [:])
    }

    init(guessing b: BookSummary, work: String) {
        let count = max(b.pages, 1)
        var pages = (0..<count).map { _ in Page(name: "") }
        var refs = [PageRef?](repeating: nil, count: count)
        pages[0] = Page(name: b.cover.raw.components(separatedBy: "/").last ?? "", version: b.v)
        refs[0] = PageRef(book: b.path, file: b.cover, version: b.v)
        book = Book(path: b.path, work: work, label: b.label, complete: false, parts: b.parts, pages: pages)
        isGuess = true
        self.refs = refs
        cropping = .off
        stamp = ""
        group(paired: false, pins: [:])
    }

    mutating func group(paired: Bool, pins: [Int: Pin]) {
        faces = paired ? Spreads.faces(book.pages, measured: book.complete, pins: pins)
            : Spreads.singles(book.pages.count)
        faceOf = []
        faceOf.reserveCapacity(book.pages.count)
        for (i, f) in faces.enumerated() { for _ in f.pages { faceOf.append(i) } }
    }

    var count: Int { book.pages.count }

    func face(with page: Int) -> Face { faces[faceOf[min(max(page, 0), count - 1)]] }
}
