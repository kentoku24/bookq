import BookqCore
import Combine
import Foundation

/// Asks before a folder is hidden or shown again, sends the change, and
/// says so when it could not be made. The eye on a tile and the long-press
/// menu both go through here.
///
/// The question names the works that go along (`VisibilityImpact`), and
/// that everybody who uses this server is affected.
@MainActor
final class VisibilityPrompt: ObservableObject {
    struct Change: Equatable {
        let path: String
        let hides: Bool
    }

    /// One alert, as it is read.
    struct Dialog: Equatable {
        /// Two refusals in a row read the same and are still two alerts.
        let id = UUID()
        let title: String
        let message: String
        /// The change in question; nil when there is nothing left to decide.
        let change: Change?

        /// The button that changes nothing.
        var dismiss: String { change == nil ? "OK" : "やめる" }
        var confirm: String? { change.map { $0.hides ? "隠す" : "戻す" } }
    }

    /// How long the question waits for the list of works.
    static let patience: TimeInterval = 3

    /// The alert on screen.
    @Published private(set) var shown: Dialog?
    /// Set while the screen has to stay black (`PairStore.isBlackedOut`).
    /// Questions are taken back; what could not be done is said afterwards.
    var isSilenced = false {
        didSet {
            guard isSilenced != oldValue else { return }
            guard isSilenced else { return showNext() }
            withdraw()
            if let shown { waiting.insert(shown, at: 0) }
            shown = nil
        }
    }
    /// Those that came while another one was.
    private var waiting: [Dialog] = []
    /// A question being put together. Further taps meanwhile are ignored:
    /// its alert comes up within `patience`.
    private var asking: Task<Void, Never>?
    private var showAll: AnyCancellable?

    private let visibility: VisibilityStore
    private let apiProvider: () -> BookqAPI?
    /// Injectable for tests; must throw when its task is cancelled.
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    init(visibility: VisibilityStore, apiProvider: @escaping () -> BookqAPI?,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
             try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
         }) {
        self.visibility = visibility
        self.apiProvider = apiProvider
        self.sleep = sleep
        // Folders are hidden and shown in 全表示モード only, and a question
        // left standing would name what is hidden outside of it.
        showAll = visibility.$showAll.sink { [weak self] on in
            if !on { self?.withdraw() }
        }
    }

    // MARK: - Asking

    /// `path` is the top-level folder on the tile.
    func ask(_ path: String, hides: Bool) {
        guard visibility.showAll, asking == nil else { return }
        asking = Task {
            let works = await works(hiddenOnly: !hides)
            guard !Task.isCancelled else { return }
            asking = nil
            show(Self.question(.init(path: path, hides: hides), among: works))
        }
    }

    /// `works`: those on the shelf when hiding, the hidden ones when
    /// showing; nil when they could not be read.
    static func question(_ change: Change, among works: [WorksListing.Work]?) -> Dialog {
        // As the tile names it.
        let name = BrowseModel.splitDisplayName(change.path).leaf
        var along = "一緒に変わる作品を確かめられませんでした。"
        if let works {
            along = ""
            if change.hides {
                let (gone, thinned) = VisibilityImpact.hiding(change.path, named: name, among: works)
                if !gone.isEmpty {
                    along += "同じフォルダにある\(VisibilityImpact.names(gone))も一緒に隠れます。"
                }
                if !thinned.isEmpty {
                    along += "\(VisibilityImpact.names(thinned))は一部の巻が隠れます。"
                }
            } else {
                let back = VisibilityImpact.showing(change.path, named: name, among: works)
                if !back.isEmpty {
                    along += "同じフォルダにある\(VisibilityImpact.names(back))も一緒に戻ります。"
                }
            }
        }
        return change.hides
            ? Dialog(title: "「\(name)」を棚から隠しますか？",
                     message: along + "このサーバーを使う全員の棚から消えます。全表示モードでいつでも戻せます。",
                     change: change)
            : Dialog(title: "「\(name)」を棚に戻しますか？",
                     message: along + "このサーバーを使う全員の棚に出ます。",
                     change: change)
    }

    /// nil when the list cannot be read, or not within `patience`. The
    /// request that lost the race is cancelled, not waited for.
    private func works(hiddenOnly: Bool) async -> [WorksListing.Work]? {
        guard let api = apiProvider() else { return nil }
        let (answers, answer) = AsyncStream.makeStream(of: [WorksListing.Work]?.self)
        let reading = Task { answer.yield(try? await api.works(hiddenOnly: hiddenOnly).works) }
        let limit = Task { [sleep] in
            try await sleep(Self.patience)
            answer.yield(nil)
        }
        defer {
            reading.cancel()
            limit.cancel()
        }
        for await first in answers { return first }
        return nil
    }

    // MARK: - Answering

    /// 隠す or 戻す was tapped.
    func confirm(_ change: Change) {
        // Taken in this very turn: the order of the taps is the order the
        // changes are sent in.
        let sent = visibility.change(change.path, hidden: change.hides)
        Task {
            do {
                try await sent.value
            } catch is CancellationError {
                // Another account by now; it asked for nothing.
            } catch {
                show(Dialog(title: change.hides ? "隠せませんでした" : "棚に戻せませんでした",
                            message: "サーバーにつながっているときに、もう一度お試しください。",
                            change: nil))
            }
        }
    }

    /// `dialog` was closed, whichever button it was.
    func close(_ dialog: Dialog) {
        guard shown == dialog else { return }
        showNext()
    }

    private func show(_ dialog: Dialog) {
        waiting.append(dialog)
        if shown == nil { showNext() }
    }

    private func showNext() {
        shown = waiting.isEmpty || isSilenced ? nil : waiting.removeFirst()
    }

    /// Takes back the questions, also the one being put together.
    private func withdraw() {
        asking?.cancel()
        asking = nil
        waiting.removeAll { $0.change != nil }
        if let shown, shown.change != nil { close(shown) }
    }
}
