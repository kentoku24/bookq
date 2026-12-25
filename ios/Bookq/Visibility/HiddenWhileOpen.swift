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
