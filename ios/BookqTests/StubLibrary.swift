import BookqCore
import Foundation
@testable import Bookq

/// A stubbed server with a library of archives, for the volumes that cannot
/// be opened: what its tree, its listings, its list of works and
/// `/api/v1/book` say.
struct StubLibrary: Sendable {
    /// The archives in the tree and their page counts, "folder/name.zip",
    /// in tree order.
    var tree: [(path: String, pages: Int)] = []
    /// Page counts in `/api/v1/works`, and in its list of hidden works.
    var works: [String: Int] = [:]
    var hidden: [String: Int] = [:]
    /// The status of `/api/v1/works`.
    var worksStatus = 200
    /// The status of `/api/v1/book` for a volume; 404 for any other.
    var book: [String: Int] = [:]

    /// `volumes`, of which `broken` hold no page and the others two.
    static func shelf(_ volumes: [String], broken: [String]) -> StubLibrary {
        StubLibrary(tree: volumes.map { ($0, broken.contains($0) ? 0 : 2) },
                    works: Dictionary(uniqueKeysWithValues: volumes.map {
                        ($0, broken.contains($0) ? 0 : 2)
                    }))
    }

    func serve() {
        StubURLProtocol.asyncHandler = nil
        StubURLProtocol.handler = { answer($0) }
    }

    /// Like `serve`, but `/api/v1/book` answers only once `gate` opens.
    func serve(holdingBookUntil gate: AsyncGate) {
        StubURLProtocol.asyncHandler = { request in
            if request.url?.path == "/api/v1/book" { await gate.wait() }
            return answer(request)
        }
    }

    func answer(_ request: URLRequest) -> StubURLProtocol.Response {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        switch request.url?.path {
        case "/api/v1/tree":
            return StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": nodes])
        case "/api/v1/images":
            // A damaged file is no error here: its listing is empty.
            let path = query?.first { $0.name == "folder" }?.value ?? ""
            guard let volume = tree.first(where: { $0.path == path }) else {
                return StubURLProtocol.Response(status: 404, body: Data())
            }
            return StubURLProtocol.json(["folder": path, "images": Self.names(volume.pages)])
        case "/api/v1/works":
            guard worksStatus == 200 else {
                return StubURLProtocol.Response(status: worksStatus, body: Data())
            }
            return listing(query?.contains { $0.name == "hidden" } == true ? hidden : works)
        case "/api/v1/book":
            let path = query?.first { $0.name == "path" }?.value ?? ""
            return StubURLProtocol.json([:] as [String: Any], status: book[path] ?? 404)
        default:
            return StubURLProtocol.Response(status: 500, body: Data())
        }
    }

    static func names(_ pages: Int) -> [String] { (0..<pages).map { "p\($0).jpg" } }

    private var nodes: [[String: Any]] {
        var folders: [String] = []
        for volume in tree where !folders.contains(ServerPath.parent(of: volume.path)) {
            folders.append(ServerPath.parent(of: volume.path))
        }
        return folders.map { folder in
            let volumes = tree.filter { ServerPath.parent(of: $0.path) == folder }
            return ["name": folder, "type": "folder", "children": volumes.map { volume in
                ["name": ServerPath.components(volume.path).last!, "type": "folder", "archive": true,
                 "children": Self.names(volume.pages).map { ["name": $0, "type": "image"] }]
                    as [String: Any]
            }]
        }
    }

    private func listing(_ volumes: [String: Int]) -> StubURLProtocol.Response {
        let books: [[String: Any]] = volumes.sorted { $0.key < $1.key }.map {
            ["path": $0.key, "label": $0.key, "kind": "volume", "pages": $0.value]
        }
        return StubURLProtocol.json(
            ["works": [["id": "w", "title": "W", "books": books] as [String: Any]]])
    }

    /// Requests for `path` whose query holds `name=value`.
    static func hits(_ path: String, _ name: String, _ value: String) -> Int {
        StubURLProtocol.requests.filter { rec in
            guard let url = rec.request.url, url.path == "/" + path else { return false }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(URLQueryItem(name: name, value: value)) == true
        }.count
    }
}

extension LibraryStore {
    /// Loads the tree and waits until the server was asked about the
    /// volumes that look broken.
    @MainActor
    func loadAndCheck() async {
        await load()
        await brokenCheck.running?.value
    }

    /// Removes the snapshot a load left in Application Support.
    @MainActor
    static func removeSnapshot(host: String) {
        try? FileManager.default.removeItem(at: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(snapshotFileName(host: host)))
    }
}
