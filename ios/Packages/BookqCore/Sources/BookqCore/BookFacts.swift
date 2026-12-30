import Foundation

/// The blank margin of a page, each side as a fraction of the page.
public struct PageMargins: Hashable, Codable, Sendable {
    public var left: Double
    public var top: Double
    public var right: Double
    public var bottom: Double

    public init(left: Double, top: Double, right: Double, bottom: Double) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public static let none = PageMargins(left: 0, top: 0, right: 0, bottom: 0)
}

/// What the server measured on one page. 0 (or empty) means "nothing found"
/// or "not measured yet" — `BookFacts.complete` tells the two apart.
public struct PageFacts: Codable, Sendable {
    /// The page's file, relative to the chapter that lists it.
    public var name: String
    /// Changes when the file does.
    public var version: String
    public var width: Int
    public var height: Int
    public var trim: PageMargins
    /// Positive: looks like a right-hand page. Negative: a left-hand one.
    public var lean: Double
    /// How well the drawing runs on into the next page; negative when the
    /// two are different drawings.
    public var join: Double
    /// Heights (fractions) of the gutters between tiers of panels.
    public var cuts: [Double]

    enum CodingKeys: String, CodingKey {
        case name = "n", version = "v", width = "w", height = "h"
        case trim, lean, join, cuts
    }

    public init(name: String, version: String = "", width: Int = 0, height: Int = 0,
                trim: PageMargins = .none, lean: Double = 0, join: Double = 0,
                cuts: [Double] = []) {
        self.name = name
        self.version = version
        self.width = width
        self.height = height
        self.trim = trim
        self.lean = lean
        self.join = join
        self.cuts = cuts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        let t = try c.decodeIfPresent([Double].self, forKey: .trim) ?? []
        trim = t.count == 4
            ? PageMargins(left: t[0], top: t[1], right: t[2], bottom: t[3]) : .none
        lean = try c.decodeIfPresent(Double.self, forKey: .lean) ?? 0
        join = try c.decodeIfPresent(Double.self, forKey: .join) ?? 0
        cuts = try c.decodeIfPresent([Double].self, forKey: .cuts) ?? []
    }

    /// The server's own shape, so that a copy kept on the device reads back
    /// through the same decoder.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(version, forKey: .version)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode([trim.left, trim.top, trim.right, trim.bottom], forKey: .trim)
        try c.encode(lean, forKey: .lean)
        try c.encode(join, forKey: .join)
        try c.encode(cuts, forKey: .cuts)
    }
}

/// `GET /api/v1/book`: one volume with what the server measured on its
/// pages. `pages` runs through all chapters in reading order; `parts` says
/// how many of them each chapter has.
public struct BookFacts: Codable, Sendable {
    /// Every page has been looked at.
    public var complete: Bool
    /// The volume's own path (`WorksListing.Book.path`).
    public var path: String
    public var parts: [WorksListing.Part]
    public var pages: [PageFacts]

    public init(path: String, complete: Bool = true,
                parts: [WorksListing.Part] = [], pages: [PageFacts]) {
        self.path = path
        self.complete = complete
        self.parts = parts
        self.pages = pages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        complete = try c.decode(Bool.self, forKey: .complete)
        parts = try c.decodeIfPresent([WorksListing.Part].self, forKey: .parts) ?? []
        pages = try c.decodeIfPresent([PageFacts].self, forKey: .pages) ?? []
    }

    /// The folders (or archives) its pages lie in, in reading order.
    public var leaves: [String] { parts.isEmpty ? [path] : parts.map(\.path) }

    /// The pages of the chapter `leaf`, as a range of `pages`. nil when the
    /// volume has no such chapter — `/api/v1/works` can still list one that
    /// was deleted, and counting it would give a page another page's facts.
    public func range(ofLeaf leaf: String) -> Range<Int>? {
        if parts.isEmpty {
            return ServerPath.same(path, leaf) ? pages.indices : nil
        }
        var start = 0
        for part in parts {
            let end = start + max(part.pages, 0)
            if ServerPath.same(part.path, leaf) {
                return min(start, pages.count)..<min(end, pages.count)
            }
            start = end
        }
        return nil
    }

    /// The volume's page that `name` in the chapter `leaf` is, by bytes.
    /// Chapters often use the same names, so only `leaf`'s own are searched.
    public func index(ofLeaf leaf: String, name: String) -> Int? {
        guard let range = range(ofLeaf: leaf) else { return nil }
        return pages[range].firstIndex { ServerPath.same($0.name, name) }
    }

    /// What is known about `name` in the chapter `leaf`.
    public func page(ofLeaf leaf: String, name: String) -> PageFacts? {
        index(ofLeaf: leaf, name: name).map { pages[$0] }
    }

    /// The same chapters and the same files in the same order, whatever is
    /// known about them.
    public func hasPages(of other: BookFacts) -> Bool {
        parts.elementsEqual(other.parts) {
            ServerPath.same($0.path, $1.path) && $0.pages == $1.pages
        } && pages.elementsEqual(other.pages) {
            $0.version == $1.version && ServerPath.same($0.name, $1.name)
        }
    }

    /// This, with the facts of `old` for pages this one has no size for: the
    /// server answers `complete` without a size for a page it cannot read
    /// just now. Only for the same pages.
    public func keepingSizes(of old: BookFacts) -> BookFacts {
        guard hasPages(of: old) else { return self }
        var out = self
        for i in pages.indices where pages[i].width == 0 && old.pages[i].width > 0 {
            out.pages[i] = old.pages[i]
        }
        return out
    }
}
