import BookqCore
import SwiftUI

/// `/thumb` width buckets the server is asked for. The smallest bucket
/// that covers the cell's pixel width wins: a 110 pt tile on a 3× phone
/// fetches 400, a large shelf cover 800, a 44 pt list thumb 200 — every
/// cover stays sharp without decoding pixels nobody sees.
enum ThumbWidth {
    static let buckets = [200, 400, 800]

    static func bucket(points: CGFloat, scale: CGFloat) -> Int {
        let px = points * max(scale, 1)
        return buckets.first { CGFloat($0) >= px } ?? buckets[buckets.count - 1]
    }

    /// Every bucket, `width` first and then the nearest; of two as near, the
    /// sharper one.
    static func nearest(to width: Int) -> [Int] {
        let own = buckets.firstIndex { $0 >= width } ?? buckets.count - 1
        return buckets.indices
            .sorted { (abs($0 - own), -$0) < (abs($1 - own), -$1) }
            .map { buckets[$0] }
    }
}

/// Display strings for a leaf (continue shelf, downloads): the work it
/// belongs to as the title, the leaf itself as the chapter line.
enum WorkTitle {
    /// The tile that reads a folder's own pages. For those at the top of the
    /// library, which are in no folder, there is no other name.
    static let ownPages = "このフォルダを読む"

    @MainActor
    static func of(_ path: String, in library: LibraryStore?) -> (title: String, chapter: String?) {
        guard !path.isEmpty else { return (ownPages, nil) }
        let leafName = library?.node(at: path)?.name ?? lastComponent(path)
        let leaf = BrowseModel.splitDisplayName(leafName)
        let parentPath = library?.parentPath(of: path) ?? ""
        if !parentPath.isEmpty {
            let parentName = library?.node(at: parentPath)?.name ?? lastComponent(parentPath)
            return (BrowseModel.splitDisplayName(parentName).leaf, leaf.leaf)
        }
        // A root-level node: a flattened chain ("Series/vol1" as one
        // name) still reads as series + volume.
        if let parent = leaf.parent { return (parent, leaf.leaf) }
        return (leaf.leaf, nil)
    }

    /// Title and chapter in one line, for a sentence that must say which
    /// volume it is about.
    @MainActor
    static func full(_ path: String, in library: LibraryStore?) -> String {
        let names = of(path, in: library)
        return [names.title, names.chapter].compactMap { $0 }.joined(separator: " ")
    }

    static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

extension View {
    /// Registers this view as the reader zoom transition's source. A
    /// no-op without a namespace (Reduce Motion, previews) and before
    /// iOS 18, where the zoom transition does not exist.
    func readerZoomSource(_ id: String) -> some View {
        modifier(ReaderZoomSource(id: id))
    }

    /// Bottom toast shared by both tabs: download results from the
    /// offline store, and the shell's own notices.
    func shellToast() -> some View {
        modifier(ShellToast())
    }
}

/// The value a zoom source id ("tile:<path>", "resume:<path>", …) is
/// matched by. Source and destination both go through here: the plain
/// string would match an NFC tile with its NFD sibling's reader (`String`
/// equality folds the two), the `ServerPath.key` form compares bytes.
enum ReaderZoomID {
    static func transitionID(_ sourceID: String) -> String {
        ServerPath.key(sourceID)
    }
}

private struct ReaderZoomSource: ViewModifier {
    let id: String
    @Environment(\.readerZoomNamespace) private var namespace

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), let namespace {
            content.matchedTransitionSource(id: ReaderZoomID.transitionID(id),
                                            in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: Theme.coverCorner))
            }
        } else {
            content
        }
    }
}

struct ShellToast: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @Environment(OfflineStore.self) private var offline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The newer of the offline store's toast and the app's notice: a
    /// lingering download toast hid a refusal the user had just caused.
    /// The stamps outlive the texts, so one overtaken by a newer one stays
    /// down even after the newer one clears (its own clock may run longer).
    static func shown(toast: String?, toastAt: Date, notice: String?,
                      noticeAt: Date) -> (text: String, fromNotice: Bool)? {
        if let notice, noticeAt >= toastAt { return (notice, true) }
        if let toast, toastAt > noticeAt { return (toast, false) }
        return nil
    }

    func body(content: Content) -> some View {
        let shown = Self.shown(toast: offline.toast, toastAt: offline.toastAt,
                               notice: model.notice, noticeAt: model.noticeAt)
        let text = shown?.text
        let isError = shown?.fromNotice == true && model.noticeIsError
        content
            .overlay(alignment: .bottom) {
                if let text {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(isError ? Color.white : Color.primary)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background {
                            if isError {
                                Capsule().fill(Color.red.opacity(0.85))
                            } else {
                                Capsule().fill(.ultraThinMaterial)
                            }
                        }
                        .overlay(Capsule().strokeBorder(Theme.hairline))
                        .padding(.bottom, 24)
                        .transition(reduceMotion
                                    ? .opacity
                                    : .move(edge: .bottom).combined(with: .opacity))
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: text)
    }
}

/// Reading progress along a cover's bottom edge: a faint full-width track
/// with the accent fill on top, so 0 % and "no data" never look alike
/// (nothing is drawn without progress at all).
struct CoverProgressBar: View {
    let fraction: Double
    var height: CGFloat = 3

    var body: some View {
        if fraction > 0 {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.track)
                    Rectangle()
                        .fill(Theme.accent)
                        .frame(width: geo.size.width * min(fraction, 1))
                }
            }
            .frame(height: height)
            .accessibilityHidden(true)
        }
    }
}

/// Section title row: a heading with an optional trailing count.
struct SectionHeading: View {
    let title: String
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
    }
}
