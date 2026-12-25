import BookqCore
import CryptoKit
import Foundation
import os

/// The regular `/api/v1/works` list as the device keeps it, per server and
/// account, for when the server cannot be asked: `BookFactsStore` finds a
/// leaf's volume in it, `ArrivalDates` when the books of a folder came in.
///
/// The hidden list is never written to the device.
@MainActor
final class KeptWorks {
    private struct Held {
        var scope: String
        var listing: WorksListing?
        /// The server's tag for `listing`, when this run fetched it.
        var tag: String?
    }
    private var held: Held?
    private let scopeProvider: () -> String
    private let files: ScopedFiles

    init(scopeProvider: @escaping () -> String, root: URL? = nil) {
        self.scopeProvider = scopeProvider
        files = ScopedFiles(root: root ?? BookFactsStore.defaultRoot)
    }

    /// The server and account the list belongs to right now.
    var scope: String { scopeProvider() }

    var listing: WorksListing? { current().listing }

    func keep(_ listing: WorksListing, tag: String?) {
        let held = current()
        // Asked for often; it rarely changes.
        if let tag, held.tag == tag { return }
        self.held = Held(scope: held.scope, listing: listing, tag: tag)
        files.write(listing, to: "works.json", scope: held.scope)
    }

    private func current() -> Held {
        let scope = scope
        if let held, held.scope == scope { return held }
        let read = Held(scope: scope, listing: files.read(WorksListing.self, from: "works.json",
                                                          scope: scope))
        held = read
        return read
    }
}

/// JSON files under one directory per server and account.
struct ScopedFiles {
    let root: URL

    private static let log = Logger(subsystem: "dev.bookq.reader", category: "book-facts")

    /// Any string as a file name of fixed length, distinct by its bytes.
    static func name(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func directory(_ scope: String) -> URL {
        root.appendingPathComponent(Self.name(scope), isDirectory: true)
    }

    func read<T: Decodable>(_ type: T.Type, from name: String, scope: String) -> T? {
        (try? Data(contentsOf: directory(scope).appendingPathComponent(name)))
            .flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    func write(_ value: some Encodable, to name: String, scope: String) {
        do {
            var dir = directory(scope)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Derived from the server, and it can be fetched again.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            try JSONEncoder().encode(value)
                .write(to: dir.appendingPathComponent(name), options: .atomic)
        } catch {
            Self.log.error("cannot keep \(name, privacy: .public): \(error)")
        }
    }
}
