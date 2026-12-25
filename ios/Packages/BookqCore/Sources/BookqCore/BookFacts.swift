import Foundation

/// Blank margin as a fraction of the page, `[left, top, right, bottom]`.
public struct PageTrim: Equatable, Sendable {
    public var left: Double
    public var top: Double
    public var right: Double
    public var bottom: Double

    public init(left: Double = 0, top: Double = 0, right: Double = 0, bottom: Double = 0) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public static let none = PageTrim()
}

/// One page of `/api/v1/book`.
public struct PageFacts: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
    public var width: Int
    public var height: Int
    public var trim: PageTrim
    public var lean: Double
    public var join: Double
    public var cuts: [Double]

    public init(name: String, version: String = "", width: Int = 0, height: Int = 0,
                trim: PageTrim = .none, lean: Double = 0, join: Double = 0,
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

    enum CodingKeys: String, CodingKey {
        case name = "n", version = "v", width = "w", height = "h"
        case trim, lean, join, cuts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        let t = try c.decodeIfPresent([Double].self, forKey: .trim) ?? []
        trim = t.count == 4 ? PageTrim(left: t[0], top: t[1], right: t[2], bottom: t[3]) : .none
        lean = try c.decodeIfPresent(Double.self, forKey: .lean) ?? 0
        join = try c.decodeIfPresent(Double.self, forKey: .join) ?? 0
        cuts = try c.decodeIfPresent([Double].self, forKey: .cuts) ?? []
    }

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

/// A volume's page facts from `/api/v1/book`.
public struct BookFacts: Codable, Equatable, Sendable {
    public var path: String
    public var complete: Bool
    /// nil/empty when the volume is a single folder (`parts` omitted).
    public var parts: [WorksListing.Part]?
    public var pages: [PageFacts]

    public init(path: String, complete: Bool = true,
                parts: [WorksListing.Part]? = nil, pages: [PageFacts] = []) {
        self.path = path
        self.complete = complete
        self.parts = parts
        self.pages = pages
    }

    enum CodingKeys: String, CodingKey { case path, complete, parts, pages }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        complete = try c.decodeIfPresent(Bool.self, forKey: .complete) ?? false
        parts = try c.decodeIfPresent([WorksListing.Part].self, forKey: .parts)
        pages = try c.decodeIfPresent([PageFacts].self, forKey: .pages) ?? []
    }

    /// Where a page of a chapter lies in the volume, with its facts.
    public struct PagePlace: Equatable, Sendable {
        public var part: String
        public var start: Int
        public var page: Int
        public var facts: PageFacts

        public init(part: String, start: Int, page: Int, facts: PageFacts) {
            self.part = part
            self.start = start
            self.page = page
            self.facts = facts
        }
    }

    /// Match `leaf` to a part by bytes and `name` to a page of that part by
    /// bytes. Returns the volume position of that page (0-based) and its
    /// facts. A volume without parts starts at 0 and matches its pages by
    /// name. Missing part or name → nil.
    public func pagePlace(part leaf: String, name: String) -> PagePlace? {
        if let parts, !parts.isEmpty {
            guard let i = parts.firstIndex(where: { ServerPath.same($0.path, leaf) })
            else { return nil }
            let start = parts[..<i].reduce(0) { $0 + $1.pages }
            let count = parts[i].pages
            let end = min(start + max(count, 0), pages.count)
            guard start < end else { return nil }
            for p in start..<end where ServerPath.same(pages[p].name, name) {
                return PagePlace(part: parts[i].path, start: start, page: p, facts: pages[p])
            }
            return nil
        }
        let start = 0
        guard let p = pages.firstIndex(where: { ServerPath.same($0.name, name) })
        else { return nil }
        return PagePlace(part: leaf, start: start, page: p, facts: pages[p])
    }

    /// Start position of `leaf` in this volume according to this response's
    /// own parts. nil when the volume has parts and none is `leaf`; 0 when
    /// the volume has no parts.
    public func start(ofPart leaf: String) -> Int? {
        guard let parts, !parts.isEmpty else { return 0 }
        var start = 0
        for p in parts {
            if ServerPath.same(p.path, leaf) { return start }
            start += p.pages
        }
        return nil
    }
}
