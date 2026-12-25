import SwiftUI

extension AppModel {
    /// What is open and is hidden by now goes: the reader, and every level
    /// from the hidden one down. Without a word, which would tell that there
    /// is something hidden. A judgment still pending closes nothing.
    ///
    /// The page read last is saved as at any other close. In 通常モード no
    /// view lists it (they ask `VisibilityStore`), and it is where reading
    /// goes on once the folder is back.
    func closeWhatIsHidden() {
        if case .solo(let path, _) = openReader, visibility.guardPath(path) == .hidden {
            closeSoloReader()
        }
        if let hidden = navPath.firstIndex(where: { visibility.guardPath($0.path) == .hidden }) {
            navPath.removeSubrange(hidden...)
        }
    }
}

extension View {
    /// For whatever asks about the work at `path` (nil while nothing is
    /// asked): it tells the name or the number of pages, so it goes when the
    /// work is hidden, by the judgment that closes the reader. It goes with
    /// the list it was asked in too, or it would come back with that list.
    func takenBackWhenHidden(_ path: String?, _ takeBack: @escaping () -> Void) -> some View {
        modifier(TakenBackWhenHidden(path: path, takeBack: takeBack))
    }
}

private struct TakenBackWhenHidden: ViewModifier {
    let path: String?
    let takeBack: () -> Void
    @EnvironmentObject private var visibility: VisibilityStore

    func body(content: Content) -> some View {
        content
            .onChange(of: path.map { visibility.guardPath($0) } == .hidden, initial: true) { _, isHidden in
                if isHidden { takeBack() }
            }
            .onDisappear { if path != nil { takeBack() } }
    }
}
