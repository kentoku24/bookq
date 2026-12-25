import BookqCore
import Foundation

/// The server and account a reader was opened under.
struct ReaderOwner {
    private let server: CredentialOrigin?
    private let account: String?

    init(server: URL?, account: String?) {
        self.server = server.flatMap(CredentialOrigin.init)
        self.account = account
    }

    /// `now` is another server or another account. Nobody signed in is not
    /// another account: an expired session clears the user before the same
    /// person signs in again.
    func gaveWay(to now: ReaderOwner) -> Bool {
        now.server != server || (now.account != nil && now.account != account)
    }
}

extension AppModel {
    /// The book to open by itself at launch; nil leaves the shelf. Decided
    /// from what the device keeps, never waiting for the server.
    var bookToResume: String? {
        // Without this account's own hidden list a hidden book cannot be
        // told from any other. `openWork` fails open there when offline; a
        // book nobody tapped must not.
        guard auth.user != nil, let library, visibility.hasOwnSnapshot,
              // The solo reader would cover the pair about to reconnect.
              !pair.hasSavedMember else { return nil }
        return ResumeOpenTarget.resolve(
            records: progress.entries.map { path, entry in
                .init(path: path, page: entry.page, total: entry.total,
                      lastVisible: entry.lastVisible, ts: entry.ts)
            },
            tree: library.tree,
            isHidden: { visibility.hiddenMatch($0) != nil })
    }
}
