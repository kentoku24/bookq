import BookqCore
import Combine
import Foundation

/// Global search — `search/facets.js` `doSearch` + `loadFacets`
/// equivalent, plus a local folder-name match over the tree (spec 7.4).
/// Owns query/filters/results state; rendering stays in the browse views
/// (shared tile/list/card cells).
///
/// Two sources, one mode: the server metadata index only knows works
/// that carry comic metadata, so a plain library would never find
/// anything by name. Folder names are matched locally — instantly, and
/// offline too — while the server query runs only when online.
@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { queryChanged() } }
    @Published private(set) var active = false        // searchMode
    @Published private(set) var results: [ComicMetadata] = []
    /// Tree folders whose name contains the query, as written or as read
    /// (max 100).
    @Published private(set) var localMatches: [FolderMatch] = []
    @Published private(set) var searching = false
    @Published var artists: Set<String> = []
    @Published var tags: Set<String> = []
    @Published private(set) var facets: Facets?
    /// What became of the server half of the current search. The results
    /// screen tells "searched, nothing found" apart from a server search
    /// that failed or was skipped offline — both used to read 「一致する
    /// 結果がありません」, as if the library had no such work.
    @Published private(set) var serverStatus: ServerStatus = .idle

    enum ServerStatus: Equatable {
        /// No query, or the server call is still out.
        case idle
        case ok
        /// The server answered with an error, or gave up building its index.
        case failed
        /// Offline (or no API client): only the local folder names were searched.
        case skipped
    }

    private let apiProvider: () -> BookqAPI?
    private let showAll: () -> Bool
    /// Folder-name matches for a query, with the artist/tag chips applied
    /// before the match limit (`LibraryStore.folderMatches`).
    private let localMatcher: (String, Set<String>, Set<String>) -> [FolderMatch]
    private let isOnline: () -> Bool
    private var searchGen = 0
    private var facetGen = 0
    private var debounceTask: Task<Void, Never>?
    /// Query the current server `results` belong to — a failed or skipped
    /// server call clears results that answered an older query.
    private var resultsQuery: String?
    /// Query `localMatches` belong to; nil outside search mode.
    private var matchedQuery: String?

    init(apiProvider: @escaping () -> BookqAPI?,
         showAll: @escaping () -> Bool = { false },
         localMatcher: @escaping (String, Set<String>, Set<String>) -> [FolderMatch] = { _, _, _ in [] },
         isOnline: @escaping () -> Bool = { true }) {
        self.apiProvider = apiProvider
        self.showAll = showAll
        self.localMatcher = localMatcher
        self.isOnline = isOnline
    }

    /// Input debounce — web `searchTimer = setTimeout(doSearch, 300)`.
    private func queryChanged() {
        debounceTask?.cancel()
        let q = query
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await self?.search(q)
        }
    }

    /// Facet toggle/chip-remove path — immediate re-search (same debounce
    /// the web chips use, triggered explicitly).
    func filtersChanged() { queryChanged() }

    /// `doSearch` — generation-guarded; empty query exits search mode.
    /// Local folder matches land synchronously (search mode engages even
    /// with no network); the server call follows when online.
    func search(_ q: String? = nil) async {
        let query = (q ?? self.query).trimmingCharacters(in: .whitespacesAndNewlines)
        searchGen += 1
        let gen = searchGen
        guard !query.isEmpty else {
            active = false; results = []; localMatches = []; searching = false
            resultsQuery = nil
            matchedQuery = nil
            serverStatus = .idle
            return
        }
        // The chips narrow the folder-name matches too (web
        // `nodeMatchesFilters`), not only the works the server returns.
        localMatches = localMatcher(query, artists, tags)
        matchedQuery = query
        active = true
        guard isOnline(), let api = apiProvider() else {
            dropStaleResults(for: query)
            serverStatus = .skipped
            // An older search still waiting on the server never clears
            // the flag (its generation is stale): this one is done.
            searching = false
            return
        }
        serverStatus = .idle
        searching = true
        defer { if gen == searchGen { searching = false } }
        do {
            guard let res = try await api.search(
                q: query, artist: artists.sorted(), tag: tags.sorted(),
                includeHidden: showAll()) else {
                if gen == searchGen {
                    dropStaleResults(for: query)
                    serverStatus = .failed
                }
                return
            }
            // Post-decode staleness check (web re-checks after res.json())
            guard gen == searchGen else { return }
            results = res.results
            resultsQuery = query
            serverStatus = .ok
        } catch {
            // Web keeps prior results on error — but only while they
            // still answer this query; otherwise they would sit beside
            // the new local matches as if they belonged to it.
            if gen == searchGen {
                dropStaleResults(for: query)
                serverStatus = .failed
            }
        }
    }

    /// The folder names can be told better than when the query was typed
    /// (their readings are in place): match them again. The works the
    /// server found stay as they are.
    func matchFoldersAgain() {
        guard let matchedQuery else { return }
        localMatches = localMatcher(matchedQuery, artists, tags)
    }

    private func dropStaleResults(for query: String) {
        guard resultsQuery != query else { return }
        results = []
        resultsQuery = nil
    }

    /// `loadFacets` — facet options for the filter sheet; refetched on
    /// showAll toggles (include_hidden affects the server-side set).
    func loadFacets() async {
        facetGen += 1
        let gen = facetGen
        guard let api = apiProvider() else { return }
        do {
            guard let f = try await api.facets(
                path: "", includeHidden: showAll()) else { return }
            guard gen == facetGen else { return }
            facets = f
        } catch {}
    }

    func toggleArtist(_ a: String) {
        if artists.contains(a) { artists.remove(a) } else { artists.insert(a) }
    }

    func toggleTag(_ t: String) {
        if tags.contains(t) { tags.remove(t) } else { tags.insert(t) }
    }

    func resetFilters() { artists = []; tags = [] }

    /// Clear query + exit search mode (result-tap path clears input too).
    func clear() {
        debounceTask?.cancel()
        searchGen += 1
        query = ""
        // `query`'s didSet re-armed the debounce — this clear is final.
        debounceTask?.cancel()
        active = false
        results = []
        localMatches = []
        serverStatus = .idle
        resultsQuery = nil
        matchedQuery = nil
        searching = false
    }
}
