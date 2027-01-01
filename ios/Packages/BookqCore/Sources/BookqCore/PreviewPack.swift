import Foundation

/// `GET /api/v1/book-previews`: a small JPEG of every page of a volume, in
/// one body — the number of pages, the length of each picture (both
/// little-endian `u32`), then the pictures in page order. A page the server
/// cannot read has length 0.
///
/// The pages are the volume's (`BookFacts.pages`), through all its chapters.
public struct PreviewPack: Sendable {
    private let data: Data
    private let pictures: [Range<Data.Index>]

    /// nil when `data` is not a whole pack: what is cut off cannot be told
    /// from what follows it, so none of it is used.
    public init?(_ data: Data) {
        let field = 4
        func number(at offset: Int) -> Int {
            (0..<field).reduce(0) {
                $0 | Int(data[data.startIndex + offset + $1]) << (8 * $1)
            }
        }
        guard data.count >= field else { return nil }
        let count = number(at: 0)
        // Compared as a quotient, before anything is sized by a number that
        // came over the network.
        guard count > 0, count <= (data.count - field) / field else { return nil }
        var pictures: [Range<Data.Index>] = []
        pictures.reserveCapacity(count)
        var start = data.startIndex + field * (count + 1)
        for page in 0..<count {
            let length = number(at: field * (page + 1))
            guard length <= data.endIndex - start else { return nil }
            pictures.append(start..<(start + length))
            start += length
        }
        self.data = data
        self.pictures = pictures
    }

    public var pageCount: Int { pictures.count }

    /// The JPEG of the volume's page `page`; nil when the server made none.
    public subscript(page: Int) -> Data? {
        guard pictures.indices.contains(page), !pictures[page].isEmpty else { return nil }
        return data[pictures[page]]
    }

    /// Which page of the volume `name` in the chapter `leaf` is. nil for
    /// every page while the pack was made of another state of the volume
    /// than `facts`: all pictures after a missing page would be wrong.
    public func index(ofLeaf leaf: String, name: String, in facts: BookFacts) -> Int? {
        guard facts.pages.count == pageCount else { return nil }
        return facts.index(ofLeaf: leaf, name: name)
    }
}
