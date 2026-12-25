import Foundation

/// Which works go or come back when a top-level folder is hidden or shown.
///
/// Folders are hidden whole, and a work is what the server makes of them:
/// an author's folder holds several, and the volumes of one may lie in
/// several folders (`WorksListing.Work.roots`).
public enum VisibilityImpact {
    public typealias Work = WorksListing.Work

    /// What hiding `folder` does to `works` (those on the shelf now).
    /// `gone`: all their folders are hidden then. `thinned`: they stay,
    /// without the volumes that lie in `folder`.
    public static func hiding(_ folder: String, named name: String,
                              among works: [Work]) -> (gone: [Work], thinned: [Work]) {
        let touched = works.filter { touches($0, folder) }
        return (others(touched.filter { lies($0, within: folder) }, than: folder, named: name),
                touched.filter { !lies($0, within: folder) })
    }

    /// The works of `hidden` that come back with `folder`: one folder of
    /// theirs is enough.
    public static func showing(_ folder: String, named name: String,
                               among hidden: [Work]) -> [Work] {
        others(hidden.filter { touches($0, folder) }, than: folder, named: name)
    }

    /// 「A」「B」「C」, and how many more there are.
    public static func names(_ works: [Work]) -> String {
        let shown = works.prefix(3).map { "「\($0.title)」" }.joined()
        return works.count > 3 ? "\(shown)ほか \(works.count - 3) 作品" : shown
    }

    /// How hidden folders are compared: a hidden folder covers every
    /// spelling of itself (NFC, case), unlike paths elsewhere (`ServerPath`).
    public static func key(_ root: String) -> String {
        root.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func touches(_ work: Work, _ folder: String) -> Bool {
        work.roots.contains { key($0) == key(folder) }
    }

    private static func lies(_ work: Work, within folder: String) -> Bool {
        !work.roots.isEmpty && work.roots.allSatisfy { key($0) == key(folder) }
    }

    /// `works` without the folder itself under another guise, which would
    /// read as one more work: the work it is named after, the volume it is,
    /// or the only work in it (「作品」 in 「[作者] 作品」).
    private static func others(_ works: [Work], than folder: String, named name: String) -> [Work] {
        let isAlone = works.filter { lies($0, within: folder) }.count == 1
        return works.filter { work in
            !(work.title == name
                || work.books.contains { ServerPath.same($0.path, folder) }
                || isAlone && lies(work, within: folder))
        }
    }
}
