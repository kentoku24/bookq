/// What a reader can note about one page. The notes live in
/// `/api/v1/reader-state` (api/v1-semantics.md §11), which knows them only
/// by key: `<raw value>/<leaf path>/<file name>`, compared by bytes like
/// every server path. The #747 app writes the same keys.
@frozen public enum PageNote: String, CaseIterable, Sendable {
    /// A bookmark; its value is `{}`.
    case bookmark = "mark"
    /// A correction of the pairs, about the page and the one after it; its
    /// value is the raw value of a `PagePin`.
    case pin = "pin"

    public func key(for page: PageRef) -> String {
        rawValue + "/" + page.path
    }

    /// `PageRef.path` of the page a key is about; nil for another kind.
    public func page(ofKey key: String) -> String? {
        ServerPath.relative(key, under: rawValue)
    }
}

extension PageRef {
    /// Leaf path and file name. Compare it by bytes (`ServerPath`): the same
    /// name in two chapters, or under the NFC and the NFD spelling of a
    /// folder, is two pages.
    public var path: String {
        folder.isEmpty ? name : folder + "/" + name
    }
}
