import BookqCore
import Combine
import Foundation
import Observation

/// When the newest book of each folder came into the library, for the
/// 届いた順 of the browse levels.
///
/// Read from `/api/v1/works` only while that order is chosen: once when it
/// is chosen, and once for every tree that is new (`treeLoaded`). What
/// could not be read is read when the tree is next answered; until then the
/// dates read before stay in use, from the device after a relaunch. The
/// lists are large: they are read, added up and written off the main actor.
///
/// The dates of hidden works come from `?hidden=only`, which is read in
/// 全表示モード only and never written to the device.
@MainActor
@Observable
final class ArrivalDates {
    private enum List: CaseIterable { case regular, hidden }

    @ObservationIgnored private let apiProvider: () -> BookqAPI?
    /// 届いた順 is the order chosen.
    @ObservationIgnored private let isWanted: () -> Bool
    /// Whether a folder may be shown right now.
    @ObservationIgnored private let isListed: (String) -> Bool
    @ObservationIgnored private let works: KeptWorks

    private struct Dates {
        var scope: String
        /// nil until a list was read, from the device or the server.
        var regular: ServerPathMap<Int>?
        var hidden: ServerPathMap<Int> = [:]
    }
    @ObservationIgnored private var dates: Dates?
    /// Counts the answers taken up: what the views that asked for `lookup`
    /// follow. (`dates` itself is also filled in while they draw.)
    private var revision = 0

    /// Lists that are to be read at the next opportunity.
    @ObservationIgnored private var owed = Set(List.allCases)
    /// The requests that are out.
    @ObservationIgnored private var asking: [List: (api: BookqAPI, scope: String)] = [:]
    @ObservationIgnored private var showAll = false
    @ObservationIgnored private var showAllChanges: AnyCancellable?

    init(apiProvider: @escaping () -> BookqAPI?, works: KeptWorks,
         isWanted: @escaping () -> Bool, isListed: @escaping (String) -> Bool,
         showAll: Published<Bool>.Publisher) {
        self.apiProvider = apiProvider
        self.works = works
        self.isWanted = isWanted
        self.isListed = isListed
        showAllChanges = showAll.removeDuplicates().sink { [weak self] on in
            self?.showAll = on
            guard on else { return }
            self?.owed.insert(.hidden)
            self?.ask(.hidden)
        }
        // Ahead of the first screen.
        if isWanted() { _ = current() }
    }

    // MARK: - Dates

    /// Answers with the date of a folder; nil when none is known.
    ///
    /// Outside 全表示モード the hidden list is no longer read again. It only
    /// stands in for a work that was unhidden there, until the regular list
    /// has it; one that is still hidden has no date.
    func lookup() -> (String) -> Int? {
        _ = revision
        let dates = current(), isListed = isListed, showAll = showAll
        return { path in
            let regular = dates.regular?[path]
            guard showAll || regular == nil, let hidden = dates.hidden[path], isListed(path)
            else { return regular }
            return max(hidden, regular ?? hidden)
        }
    }

    private func current() -> Dates {
        let scope = works.scope
        if let dates, dates.scope == scope { return dates }
        if dates != nil { owed = Set(List.allCases) }
        let unread = Dates(scope: scope)
        dates = unread
        Task { [weak self, works] in
            let listing = await works.listing()
            let arrivals = await Self.arrivals(of: listing)
            // The server may have been faster.
            guard let self, let arrivals, self.dates?.scope == scope, self.dates?.regular == nil
            else { return }
            self.dates?.regular = arrivals
            self.revision += 1
        }
        return unread
    }

    private nonisolated static func arrivals(of listing: WorksListing?) async -> ServerPathMap<Int>? {
        await Task.detached(priority: .userInitiated) { listing?.arrivals }.value
    }

    // MARK: - Asking

    /// The reader chose 届いた順.
    func chosen() {
        owed = Set(List.allCases)
        askForAll()
    }

    /// The server answered for the library tree; `changed` is false when it
    /// said that nothing is new.
    func treeLoaded(changed: Bool) {
        if changed { owed = Set(List.allCases) }
        askForAll()
    }

    private func askForAll() {
        for list in List.allCases { ask(list) }
    }

    private func ask(_ list: List) {
        guard isWanted(), list == .regular || showAll, let api = apiProvider() else { return }
        let scope = current().scope
        guard owed.contains(list) else { return }
        // Once more when that answer is in: it may be from before the change.
        if let out = asking[list], out.api === api, out.scope == scope { return }
        owed.remove(list)
        asking[list] = (api, scope)
        Task { [weak self, works] in
            var listing = try? await api.works(hiddenOnly: list == .hidden)
            if list == .regular, let read = listing, self?.isCurrent(api, scope) == true {
                listing = await works.keep(read, tag: api.worksETag())
            }
            let arrivals = await Self.arrivals(of: listing)
            self?.take(listing, arrivals, as: list, from: api, scope)
        }
    }

    private func isCurrent(_ api: BookqAPI, _ scope: String) -> Bool {
        works.scope == scope && apiProvider() === api
    }

    private func take(_ listing: WorksListing?, _ arrivals: ServerPathMap<Int>?, as list: List,
                      from api: BookqAPI, _ scope: String) {
        // The app has turned to another server or account meanwhile.
        guard let out = asking[list], out.api === api, out.scope == scope else { return }
        asking[list] = nil
        var dates = current()
        guard let listing, let arrivals, isCurrent(api, scope) else {
            owed.insert(list)
            return
        }
        switch list {
        case .regular:
            dates.regular = arrivals
        case .hidden where arrivals.isEmpty && !listing.works.isEmpty:
            // The server cannot tell the times now; `keep` sees to this for
            // the regular list.
            break
        case .hidden:
            dates.hidden = arrivals
        }
        self.dates = dates
        revision += 1
        ask(list)
    }
}
